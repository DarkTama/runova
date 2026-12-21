package apps

import (
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"

	"runova/internal/artifact"
	"runova/internal/docker"
	"runova/internal/folders"
	"runova/internal/imageref"
)

const imageDefaultPort = 8080

// imageEnvSkip are variables every image carries that are no app setting.
var imageEnvSkip = []string{"PATH", "HOME", "HOSTNAME", "TERM"}

// imageReport builds the review of a pulled image: port, env, required
// folders, what will run and a warning when the image expects root.
func imageReport(ref imageref.Ref, digest string, cfg docker.ImageConfig) artifact.Report {
	r := artifact.Report{
		Kind: artifact.KindImage, Size: cfg.Size, Port: imageDefaultPort, PortSource: "bawaan",
		Language: "docker", ImageRef: ref.String(), Digest: digest, ImageUser: cfg.User, WorkingDir: cfg.WorkingDir,
		Entrypoint: cfg.Entrypoint, Cmd: cfg.Cmd,
		Env: []artifact.EnvVar{}, Folders: []artifact.DetectedFolder{}, Problems: []string{}, Warnings: []string{},
	}
	for _, p := range cfg.ExposedPorts {
		num, proto, _ := strings.Cut(p, "/")
		n, err := strconv.Atoi(num)
		if err != nil || n < 1 || n > 65535 || (proto != "" && proto != "tcp") {
			continue
		}
		if r.PortSource == "bawaan" || n < r.Port {
			r.Port, r.PortSource = n, artifact.SourceImage
		}
	}
	for _, kv := range cfg.Env {
		name, val, _ := strings.Cut(kv, "=")
		if !artifact.ValidEnvName(name) || slices.Contains(imageEnvSkip, name) {
			continue
		}
		secret := artifact.SecretName(name)
		if secret {
			val = ""
		}
		r.Env = append(r.Env, artifact.EnvVar{Name: name, Default: val, Secret: secret, Source: artifact.SourceImage})
	}
	slices.SortFunc(r.Env, func(a, b artifact.EnvVar) int { return strings.Compare(a.Name, b.Name) })
	for _, v := range cfg.Volumes {
		if v == folders.DataMount || strings.HasPrefix(v, folders.DataMount+"/") {
			continue
		}
		f, err := folders.Parse(v)
		if err != nil {
			r.Problems = append(r.Problems, fmt.Sprintf("VOLUME image %s tidak bisa disimpan: %s", v, err))
			continue
		}
		r.Folders = append(r.Folders, artifact.DetectedFolder{Folder: f, Source: artifact.SourceImage, Key: "VOLUME", Required: true})
	}
	if u := strings.TrimSpace(cfg.User); u == "" || u == "root" || u == "0" || strings.HasPrefix(u, "root:") || strings.HasPrefix(u, "0:") {
		r.Warnings = append(r.Warnings, "Image ini disiapkan untuk berjalan sebagai root. Runova menjalankannya sebagai user biasa; bila gagal, isi perintah start atau folder tersimpan.")
	}
	return r
}

// SplitCommand splits a start command into words: spaces separate, single or
// double quotes group, nothing is expanded.
func SplitCommand(s string) ([]string, error) {
	var out []string
	var cur strings.Builder
	var quote rune
	in := false
	for _, c := range s {
		switch {
		case quote != 0:
			if c == quote {
				quote = 0
			} else {
				cur.WriteRune(c)
			}
		case c == '\'' || c == '"':
			quote, in = c, true
		case c == ' ' || c == '\t':
			if in {
				out, in = append(out, cur.String()), false
				cur.Reset()
			}
		default:
			cur.WriteRune(c)
			in = true
		}
	}
	if quote != 0 {
		return nil, errors.New("Perintah start punya tanda kutip yang tidak tertutup")
	}
	if in {
		out = append(out, cur.String())
	}
	return out, nil
}

// requireImageFolders holds image apps to absolute folder paths (a relative
// one would be read against the image's WorkingDir, not /data) and to the
// folders the image cannot run without. Other kinds are not checked.
func requireImageFolders(kind artifact.Kind, report artifact.Report, list []folders.Folder, raw []string) error {
	if kind != artifact.KindImage {
		return nil
	}
	for _, p := range raw {
		if !strings.HasPrefix(strings.TrimSpace(p), "/") {
			return errors.New("App image: tulis path absolut, misalnya /app/data atau /data/storage")
		}
	}
	for _, need := range report.Folders {
		if need.Required && !slices.ContainsFunc(list, func(f folders.Folder) bool { return f.Path == need.Path }) {
			return fmt.Errorf("Folder %s wajib disimpan karena image ini menandainya sebagai VOLUME", need.Path)
		}
	}
	return nil
}
