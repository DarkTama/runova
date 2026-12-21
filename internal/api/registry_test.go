package api_test

import (
	"strconv"
	"strings"
	"testing"

	"runova/internal/store"
)

func TestRegistryCredentialLifecycle(t *testing.T) {
	e := newImageAPI(t)
	r := e.c.do("POST", "/api/registry-credentials", obj{"host": "GHCR.io", "username": "budi", "token": imgToken})
	if r.status != 201 || strings.Contains(string(r.body), imgToken) || strings.Contains(string(r.body), "token") {
		t.Fatalf("add = %d %s", r.status, r.body)
	}
	var added struct {
		ID       int64  `json:"id"`
		Host     string `json:"host"`
		Username string `json:"username"`
	}
	r.into(t, &added)
	if added.Host != "ghcr.io" || added.Username != "budi" || added.ID == 0 {
		t.Fatalf("added = %+v", added)
	}

	r = e.c.do("GET", "/api/registry-credentials", nil)
	var list []obj
	r.into(t, &list)
	if r.status != 200 || len(list) != 1 || list[0]["host"] != "ghcr.io" || list[0]["created_at"] == nil {
		t.Fatalf("list = %d %s", r.status, r.body)
	}
	if strings.Contains(string(r.body), imgToken) || strings.Contains(string(r.body), "token") || strings.Contains(string(r.body), "user_id") {
		t.Fatalf("list exposes more than id, host, username, created_at: %s", r.body)
	}

	if r := e.c.do("POST", "/api/registry-credentials", obj{"host": "ghcr.io", "username": "budi", "token": "other"}); r.status != 409 {
		t.Fatalf("second credential for a host = %d %s", r.status, r.body)
	}
	for name, body := range map[string]obj{
		"no token":   {"host": "ghcr.io", "username": "u", "token": ""},
		"no user":    {"host": "ghcr.io", "username": "", "token": "t"},
		"scheme":     {"host": "https://ghcr.io", "username": "u", "token": "t"},
		"path":       {"host": "ghcr.io/kantor", "username": "u", "token": "t"},
		"not a host": {"host": "kantor", "username": "u", "token": "t"},
	} {
		if r := e.c.do("POST", "/api/registry-credentials", body); r.status != 400 {
			t.Errorf("%s = %d %s", name, r.status, r.body)
		}
	}

	// The login is only ever stored sealed and never shows in the activity.
	acts := e.c.do("GET", "/api/activity", nil)
	if !strings.Contains(string(acts.body), store.ActRegistryAdd) || !strings.Contains(string(acts.body), "ghcr.io") ||
		!strings.Contains(string(acts.body), "budi") || strings.Contains(string(acts.body), imgToken) {
		t.Fatalf("activity = %s", acts.body)
	}

	path := "/api/registry-credentials/" + strconv.FormatInt(added.ID, 10)
	if r := e.c.do("DELETE", path, nil); r.status != 204 {
		t.Fatalf("delete = %d %s", r.status, r.body)
	}
	if r := e.c.do("DELETE", path, nil); r.status != 404 {
		t.Fatalf("delete twice = %d", r.status)
	}
	if r := e.c.do("DELETE", "/api/registry-credentials/abc", nil); r.status != 404 {
		t.Fatalf("delete bad id = %d", r.status)
	}
	acts = e.c.do("GET", "/api/activity", nil)
	if !strings.Contains(string(acts.body), store.ActRegistryDelete) || strings.Contains(string(acts.body), imgToken) {
		t.Fatalf("activity after delete = %s", acts.body)
	}
}

func TestRegistryCredentialInUse(t *testing.T) {
	e := newImageAPI(t)
	id := e.c.addCredential("ghcr.io", imgToken)
	var up uploadResult
	e.c.inspect(imgRepo+":1", int(id)).into(t, &up)
	r := e.c.do("POST", "/api/apps", obj{"upload_id": up.ID, "name": "kantor", "memory_mb": 256, "registry_credential_id": int(id)})
	if r.status != 201 {
		t.Fatalf("create = %d %s", r.status, r.body)
	}
	r = e.c.do("DELETE", "/api/registry-credentials/"+strconv.Itoa(int(id)), nil)
	if r.status != 409 || !strings.Contains(r.errMsg(t), "kantor") || strings.Contains(string(r.body), imgToken) {
		t.Fatalf("delete in use = %d %s", r.status, r.body)
	}
}
