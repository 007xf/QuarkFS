package quark

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/config"
	"github.com/rclone/rclone/fs/config/configfile"
	"github.com/rclone/rclone/fs/config/obscure"
	fslog "github.com/rclone/rclone/fs/log"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// captureLog collects what the engine would write to its log file.
func captureLog(t *testing.T) func() string {
	t.Helper()
	var mu sync.Mutex
	var text strings.Builder
	fslog.Handler.SetOutput(func(_ slog.Level, line string) {
		mu.Lock()
		defer mu.Unlock()
		text.WriteString(line)
	})
	t.Cleanup(fslog.Handler.ResetOutput)
	return func() string {
		mu.Lock()
		defer mu.Unlock()
		return text.String()
	}
}

// savedLogin records every write, already decoded.
type savedLogin struct {
	mu     sync.Mutex
	values []string
}

func (s *savedLogin) Get(string) (string, bool) { return "", false }

func (s *savedLogin) Set(key, value string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if key != "cookie" {
		s.values = append(s.values, "unexpected key "+key)
		return
	}
	s.values = append(s.values, obscure.MustReveal(value))
}

func (s *savedLogin) all() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.values...)
}

func TestQuarkFSLoginSavedAtOnce(t *testing.T) {
	saved := &savedLogin{}
	store := newCookieStore("test", "__pus=one; __puus=old; other=kept", saved, endpointSet{})
	store.update([]*http.Cookie{{Name: "__puus", Value: "second"}})
	assert.Equal(t, []string{"__pus=one; __puus=second; other=kept"}, saved.all())
	store.update([]*http.Cookie{{Name: "__puus", Value: "third"}})
	assert.Equal(t, []string{"__pus=one; __puus=second; other=kept", "__pus=one; __puus=third; other=kept"}, saved.all())
}

func TestQuarkFSLoginUnchanged(t *testing.T) {
	logged := captureLog(t)
	saved := &savedLogin{}
	store := newCookieStore("test", "__pus=one; __puus=same", saved, endpointSet{})
	store.update(nil)
	store.update([]*http.Cookie{{Name: "__puus", Value: "same"}})
	store.update([]*http.Cookie{{Name: "__puus", Value: "other"}, {Name: "__puus", Value: "same"}})
	store.update([]*http.Cookie{{Name: "missing", MaxAge: -1}})
	store.flush()
	assert.Empty(t, saved.all())
	assert.Empty(t, logged())
}

func TestQuarkFSLoginConcurrentRenewals(t *testing.T) {
	captureLog(t)
	saved := &savedLogin{}
	store := newCookieStore("test", "__pus=one; __puus=old", saved, endpointSet{})
	var wg sync.WaitGroup
	for worker := range 8 {
		wg.Go(func() {
			for i := range 25 {
				value := fmt.Sprintf("%d-%d", worker, i)
				store.update([]*http.Cookie{{Name: "__puus", Value: value}, {Name: fmt.Sprintf("own%d", worker), Value: value}})
				_ = store.header()
				if i%5 == 0 {
					store.flush()
				}
			}
		})
	}
	wg.Wait()
	all := saved.all()
	require.Equal(t, 200, len(all))
	assert.True(t, all[len(all)-1] == store.header(), "the config must end with the login in memory")
	final := cookieValues(store.header())
	for worker := range 8 {
		assert.Equal(t, []string{fmt.Sprintf("%d-24", worker)}, final[fmt.Sprintf("own%d", worker)])
	}
}

func TestQuarkFSLoginNames(t *testing.T) {
	for _, tc := range []struct {
		before, after string
		names         []string
	}{
		{"a=1; b=2", "a=1; b=2", nil},
		{"a=1;b=2", "b=2; a=1", nil},
		{"b=1; a=1; c=1", "b=2; a=2; c=1", []string{"a", "b"}},
		{"a=1; b=1", "a=1", []string{"b"}},
		{"a=1", "a=1; b=", []string{"b"}},
		{"a=1; a=2", "a=3", []string{"a"}},
		{"a=x=1", "a=x=2", []string{"a"}},
		{"a=1; A=1", "a=1; A=2", []string{"A"}},
		{"a=1", "a=1; loose; two words=1; na\nme=1; =1; \"q\"=1", nil},
	} {
		assert.Equal(t, tc.names, changedCookieNames(tc.before, tc.after), "%q", tc.before)
	}
}

func TestQuarkFSLoginNotice(t *testing.T) {
	logged := captureLog(t)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/renew" {
			http.SetCookie(w, &http.Cookie{Name: "__puus", Value: "secret-new", Path: "/"})
			http.SetCookie(w, &http.Cookie{Name: "__kp", Value: "secret-kp", Path: "/"})
			http.SetCookie(w, &http.Cookie{Name: "__pus", Value: "secret-one", Path: "/"})
			http.SetCookie(w, &http.Cookie{Name: "__puus", Value: "secret-newest", Path: "/"})
		}
	}))
	defer server.Close()
	store := newCookieStore("test", "__pus=secret-one; __puus=secret-old", &savedLogin{}, endpointSet{Drive: server.URL})
	client := &http.Client{Transport: &cookieTransport{base: http.DefaultTransport, cookies: store}}
	for _, path := range []string{"/renew", "/plain", "/renew"} {
		resp, err := client.Get(server.URL + path)
		require.NoError(t, err)
		require.NoError(t, resp.Body.Close())
	}
	lines := strings.Split(strings.TrimSpace(logged()), "\n")
	require.Len(t, lines, 1)
	assert.Regexp(t, `^\d{4}/\d\d/\d\d \d\d:\d\d:\d\d NOTICE: QuarkFS login renewed: names=__kp,__puus$`, lines[0])
	assert.NotContains(t, logged(), "secret")
}

const loginFileSize = int64(36 << 20)

// fakeQuark sends an old login to a slow content server. Quark renews the
// login in its answer, and only a renewed one is sent to the fast server.
type fakeQuark struct {
	api, content    *httptest.Server
	mu              sync.Mutex
	logins          []string // what each link request sent
	slow, fast      atomic.Int32
	contentRequests atomic.Int32
}

func newFakeQuark(t *testing.T) *fakeQuark {
	q := &fakeQuark{}
	q.content = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		q.contentRequests.Add(1)
		assert.Empty(t, r.Header.Get("Cookie"))
		if r.URL.Path == "/slow" {
			q.slow.Add(1)
		} else {
			q.fast.Add(1)
		}
		// A content server is not trusted, so this must never be accepted.
		http.SetCookie(w, &http.Cookie{Name: "__puus", Value: "from-content", Path: "/"})
		w.Header().Set("ETag", `"edition-1"`)
		w.Header().Set("Content-Length", strconv.FormatInt(loginFileSize, 10))
		_, _ = io.Copy(w, bytes.NewReader(loginFileBytes()))
	}))
	t.Cleanup(q.content.Close)
	q.api = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.URL.Path != "/1/clouddrive/file/download" {
			t.Errorf("unexpected request %s", r.URL.Path)
			w.WriteHeader(http.StatusNotFound)
			return
		}
		login := r.Header.Get("Cookie")
		q.mu.Lock()
		q.logins = append(q.logins, login)
		q.mu.Unlock()
		path := "/slow"
		if strings.Contains(login, "__puus=new") {
			path = "/fast"
		} else {
			http.SetCookie(w, &http.Cookie{Name: "__puus", Value: "new", Path: "/"})
		}
		_, _ = fmt.Fprintf(w, `{"status":200,"code":0,"data":[{"fid":"any","download_url":%q}]}`, q.content.URL+path)
	}))
	t.Cleanup(q.api.Close)
	original := currentEndpoints
	currentEndpoints.Drive = q.api.URL
	t.Cleanup(func() { currentEndpoints = original })
	return q
}

var loginFileBytes = sync.OnceValue(func() []byte {
	return bytes.Repeat([]byte("0123456789abcdef-"), int(loginFileSize)/17+1)[:loginFileSize]
})

// pacedTransport replaces the real transfer time by a fixed speed for each
// content path, so that no test waits for a slow read.
type pacedTransport struct {
	base  http.RoundTripper
	clock *fakeClock
}

func (p pacedTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	resp, err := p.base.RoundTrip(req)
	if err != nil {
		return resp, err
	}
	switch req.URL.Path {
	case "/slow":
		resp.Body = pacedBody{resp.Body, p.clock, 100_000}
	case "/fast":
		resp.Body = pacedBody{resp.Body, p.clock, 4_000_000}
	}
	return resp, nil
}

type pacedBody struct {
	io.ReadCloser
	clock *fakeClock
	bps   int64
}

func (b pacedBody) Read(p []byte) (int, error) {
	n, err := b.ReadCloser.Read(p)
	b.clock.add(time.Duration(int64(n) * int64(time.Second) / b.bps))
	return n, err
}

// loginEngine is one engine process: it only knows what is in the config file.
type loginEngine struct {
	f       *Fs
	clock   *fakeClock
	meter   *bodySpeedMeter
	notices []string
}

func startLoginEngine(t *testing.T, path, contents string) *loginEngine {
	t.Helper()
	require.NoError(t, os.WriteFile(path, []byte(contents), 0o600))
	configfile.Install()
	info, err := fs.Find("quark")
	require.NoError(t, err)
	f, err := newFs(context.Background(), "quark", "", fs.ConfigMap(info.Prefix, info.Options, "quark", nil))
	require.NoError(t, err)
	e := &loginEngine{f: f, clock: &fakeClock{}}
	e.meter = newBodySpeedMeter(e.clock.now, func(slow bool, _ int64) {
		e.notices = append(e.notices, map[bool]string{true: "slow", false: "recovered"}[slow])
	})
	f.client.Transport = pacedTransport{f.client.Transport, e.clock}
	return e
}

func (e *loginEngine) read(t *testing.T, id string) {
	t.Helper()
	obj := &Object{fs: e.f, size: loginFileSize, id: id, remote: id, parentID: rootID}
	r, err := obj.openVerified(context.Background())
	require.NoError(t, err)
	r.(*verifiedReader).meter = e.meter
	data, err := io.ReadAll(r)
	require.NoError(t, err)
	require.NoError(t, r.Close())
	require.True(t, bytes.Equal(data, loginFileBytes()))
}

func TestQuarkFSLoginRenewalMakesReadsFast(t *testing.T) {
	logged := captureLog(t)
	quark := newFakeQuark(t)
	oldPath, oldData := config.GetConfigPath(), config.Data()
	path := filepath.Join(t.TempDir(), "rclone.conf")
	require.NoError(t, config.SetConfigPath(path))
	t.Cleanup(func() {
		config.SetData(oldData)
		require.NoError(t, config.SetConfigPath(oldPath))
	})
	oldConfig := "[quark]\ntype = quark\ncookie = " + obscure.MustObscure("__pus=one; __puus=old") + "\n"

	first := startLoginEngine(t, path, oldConfig)
	first.read(t, "a")
	assert.Equal(t, []string{"slow"}, first.notices)
	// Before any shutdown the file already holds the renewed login.
	renewed, err := os.ReadFile(path)
	require.NoError(t, err)
	stored, found := config.FileGetValue("quark", "cookie")
	require.True(t, found)
	assert.Equal(t, "__pus=one; __puus=new", obscure.MustReveal(stored))
	assert.Contains(t, string(renewed), stored)

	first.read(t, "b")
	assert.Equal(t, []string{"slow", "recovered"}, first.notices)

	second := startLoginEngine(t, path, string(renewed))
	second.read(t, "a")
	assert.Empty(t, second.notices)
	assert.Less(t, second.clock.elapsed(), 10*time.Second)

	stale := startLoginEngine(t, path, oldConfig)
	stale.read(t, "a")
	assert.Equal(t, []string{"slow"}, stale.notices)
	assert.Greater(t, stale.clock.elapsed(), 5*time.Minute)

	assert.Equal(t, []string{"__pus=one; __puus=old", "__pus=one; __puus=new", "__pus=one; __puus=new", "__pus=one; __puus=old"}, quark.logins)
	assert.EqualValues(t, 2, quark.slow.Load())
	assert.EqualValues(t, 2, quark.fast.Load())
	assert.EqualValues(t, 4, quark.contentRequests.Load(), "measuring must not add requests")
	assert.Equal(t, 2, strings.Count(logged(), "QuarkFS login renewed: names=__puus\n"))
	assert.NotContains(t, logged(), "=new")
	assert.NotContains(t, logged(), "=old")
	assert.NotContains(t, logged(), "=one")
	assert.NotContains(t, logged(), stored)
}
