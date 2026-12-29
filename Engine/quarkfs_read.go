// QuarkFS: narrow, read-only recovery in the provider that owns each range.
// The client profile stays fixed across link requests and content transfers.
package quark

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/rclone/rclone/backend/quark/api"
	"github.com/rclone/rclone/fs"
	"github.com/rclone/rclone/fs/fserrors"
	"github.com/rclone/rclone/lib/rest"
)

const (
	maxContentCalls = 6
	// One cached WebDAV read in 1.2.2 made up to 12 link requests in
	// the loopback fixture. Keep one budget, including the first call.
	maxCachedLinkCalls = 12

	defaultLinkCacheTTL  = 2 * time.Minute
	maxLinkCacheTTL      = 4 * time.Minute
	linkExpiryMargin     = 60 * time.Second
	maxCachedLinkEntries = 256

	// Shorter content requests say more about latency than about speed.
	speedMinRange = int64(1 << 20)

	slowReadBPS      = 200_000
	recoveredReadBPS = 300_000
	slowReadWindow   = 60 * time.Second
	recoveryWindow   = 15 * time.Second
	// At full speed very little of the time is spent waiting, so enough data
	// also completes a recovery window.
	recoveryWindowBytes = int64(16 << 20)
	recoveryWindows     = 2
)

// bodySpeedMeter measures how fast content arrives while at least one read is
// waiting for it. Time spent outside a body read (a paused player, a link
// lookup, a retry delay) says nothing about the connection and is not counted.
type bodySpeedMeter struct {
	mu     sync.Mutex
	now    func() time.Time
	notice func(slow bool, bps int64)

	reads []*bodyRead // in progress, in the order they began
	last  time.Time

	waited time.Duration
	bytes  int64
	slow   bool
	good   int // recovery windows passed in a row
}

// bodyRead holds the time since this read began that no completed read has
// counted yet. Parallel reads therefore share their waiting time, and a
// canceled read can still be left out afterwards.
type bodyRead struct {
	uncounted time.Duration
}

// One engine process serves one account, so all of its reads share a meter.
var quarkFSBodySpeed = newBodySpeedMeter(time.Now, logBodySpeed)

func newBodySpeedMeter(now func() time.Time, notice func(slow bool, bps int64)) *bodySpeedMeter {
	return &bodySpeedMeter{now: now, notice: notice}
}

// The app matches both lines, see EngineLogMonitor.swift.
func logBodySpeed(slow bool, bps int64) {
	if slow {
		fs.Logf(nil, "QuarkFS slow read: bps=%d", bps)
	} else {
		fs.Logf(nil, "QuarkFS read recovered: bps=%d", bps)
	}
}

func (m *bodySpeedMeter) advanceLocked() {
	now := m.now()
	for _, read := range m.reads {
		read.uncounted += now.Sub(m.last)
	}
	m.last = now
}

func (m *bodySpeedMeter) begin() *bodyRead {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.advanceLocked()
	read := &bodyRead{}
	m.reads = append(m.reads, read)
	return read
}

func (m *bodySpeedMeter) end(read *bodyRead, n int, canceled bool) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.advanceLocked()
	index := slices.Index(m.reads, read)
	m.reads = slices.Delete(m.reads, index, index+1)
	if canceled {
		return
	}
	for i, other := range m.reads {
		if i < index {
			other.uncounted -= read.uncounted
		} else {
			other.uncounted = 0
		}
	}
	m.waited += read.uncounted
	m.bytes += int64(n)
	m.settleLocked()
}

// settleLocked reports under the lock, so that notices keep their order.
func (m *bodySpeedMeter) settleLocked() {
	if m.slow {
		if m.waited < recoveryWindow && m.bytes < recoveryWindowBytes {
			return
		}
	} else if m.waited < slowReadWindow {
		return
	}
	bps := m.bytes * 1e6 / max(1, m.waited.Microseconds())
	m.waited, m.bytes = 0, 0
	switch {
	case !m.slow && bps < slowReadBPS:
		m.slow, m.good = true, 0
		m.notice(true, bps)
	case m.slow && bps < recoveredReadBPS:
		m.good = 0
	case m.slow:
		if m.good++; m.good == recoveryWindows {
			m.slow = false
			m.notice(false, bps)
		}
	}
}

type cachedDownloadLink struct {
	url       string
	expiresAt time.Time
}

type downloadLinkKey struct {
	id     string
	cached bool
}

type downloadLinkFlight struct {
	done    chan struct{}
	url     string
	err     error
	waiters int
	cancel  context.CancelFunc
}

// downloadLinkCache is zero-value safe and scoped to one Fs instance (one account/profile).
// It coalesces concurrent download-link lookups (e.g. multi-stream VFS reads) and caches
// signed URLs briefly in memory only, never on disk or across accounts.
type downloadLinkCache struct {
	mu       sync.Mutex
	entries  map[string]cachedDownloadLink
	inflight map[downloadLinkKey]*downloadLinkFlight
	now      func() time.Time
}

func (c *downloadLinkCache) clock() time.Time {
	if c.now != nil {
		return c.now()
	}
	return time.Now()
}

func linkCacheTTL(rawURL string, now time.Time) time.Duration {
	u, err := url.Parse(rawURL)
	if err != nil {
		return 0
	}
	for k, vals := range u.Query() {
		switch strings.ToLower(k) {
		case "expires", "x-oss-expires", "exp":
			if len(vals) == 0 {
				continue
			}
			ts, parseErr := strconv.ParseInt(strings.TrimSpace(vals[0]), 10, 64)
			if parseErr != nil || ts <= 0 {
				continue
			}
			rem := time.Unix(ts, 0).Sub(now) - linkExpiryMargin
			if rem <= 0 {
				return 0
			}
			if rem > maxLinkCacheTTL {
				return maxLinkCacheTTL
			}
			return rem
		}
	}
	return defaultLinkCacheTTL
}

func (f *Fs) cachedDownloadURLForRead(ctx context.Context, id string, cached bool) (string, bool, error) {
	if err := ctx.Err(); err != nil {
		return "", false, err
	}
	c := &f.linkCache
	now := c.clock()
	key := downloadLinkKey{id: id, cached: cached}

	c.mu.Lock()
	if entry, ok := c.entries[id]; ok {
		if now.Before(entry.expiresAt) {
			c.mu.Unlock()
			return entry.url, true, nil
		}
		delete(c.entries, id)
	}
	if flight, ok := c.inflight[key]; ok {
		flight.waiters++
		c.mu.Unlock()
		return c.waitFlight(ctx, flight)
	}
	if c.inflight == nil {
		c.inflight = make(map[downloadLinkKey]*downloadLinkFlight)
	}
	callCtx, callCancel := context.WithCancel(context.WithoutCancel(ctx))
	flight := &downloadLinkFlight{
		done:    make(chan struct{}),
		waiters: 1,
		cancel:  callCancel,
	}
	c.inflight[key] = flight
	c.mu.Unlock()

	go func() {
		u, err := f.downloadURLForRead(callCtx, id, cached)
		finishNow := c.clock()
		c.mu.Lock()
		delete(c.inflight, key)
		if err == nil && u != "" {
			if ttl := linkCacheTTL(u, finishNow); ttl > 0 {
				if c.entries == nil {
					c.entries = make(map[string]cachedDownloadLink)
				}
				if len(c.entries) >= maxCachedLinkEntries {
					var oldestKey string
					var oldestTime time.Time
					for k, e := range c.entries {
						if !finishNow.Before(e.expiresAt) {
							delete(c.entries, k)
						} else if oldestKey == "" || e.expiresAt.Before(oldestTime) {
							oldestKey = k
							oldestTime = e.expiresAt
						}
					}
					if len(c.entries) >= maxCachedLinkEntries && oldestKey != "" {
						delete(c.entries, oldestKey)
					}
				}
				c.entries[id] = cachedDownloadLink{url: u, expiresAt: finishNow.Add(ttl)}
			}
		}
		flight.url = u
		flight.err = err
		close(flight.done)
		c.mu.Unlock()
		callCancel()
	}()

	return c.waitFlight(ctx, flight)
}

func (c *downloadLinkCache) waitFlight(ctx context.Context, flight *downloadLinkFlight) (string, bool, error) {
	select {
	case <-flight.done:
		return flight.url, false, flight.err
	case <-ctx.Done():
		c.mu.Lock()
		flight.waiters--
		shouldCancel := flight.waiters <= 0
		cancel := flight.cancel
		c.mu.Unlock()
		if shouldCancel && cancel != nil {
			cancel()
		}
		return "", false, ctx.Err()
	}
}

func (f *Fs) invalidateDownloadURL(id, rawURL string) {
	c := &f.linkCache
	c.mu.Lock()
	defer c.mu.Unlock()
	if entry, ok := c.entries[id]; ok && (rawURL == "" || entry.url == rawURL) {
		delete(c.entries, id)
	}
}

// QuarkFSGuard scopes a version pin to a cache item or one uncached handle.
// Never pin a directory's shared Object forever: a fresh open can see new data.
func (o *Object) QuarkFSGuard(check func(string) bool) fs.Object {
	copy := *o
	// Only a read-only cache item supplies its own version check.
	copy.cachedRead = check != nil
	if check == nil {
		var mu sync.Mutex
		var version string
		check = func(next string) bool {
			mu.Lock()
			defer mu.Unlock()
			if version == "" {
				version = next
			}
			return version == next
		}
	}
	copy.checkVersion = check
	return &copy
}

// Interpret only decoded fields from the download link endpoint. Never
// infer size restrictions from a message, a URL or a numeric substring.
func linkSizeResponse(resp *http.Response, result *api.DownloadResponse, err error) bool {
	if resp == nil {
		return false
	}
	var payload api.Response
	switch resp.StatusCode {
	case http.StatusOK:
		if err != nil || result == nil {
			return false
		}
		payload = result.Response
	case http.StatusBadRequest, http.StatusForbidden:
		var apiErr *api.Error
		if !errors.As(err, &apiErr) {
			return false
		}
		payload = apiErr.Response
	default:
		return false
	}
	switch payload.Status {
	case 0, http.StatusOK, http.StatusBadRequest, http.StatusForbidden:
		return payload.Code == 23018
	}
	return false
}

// Count gateway and size responses in the same budget. CallNoRetry keeps
// the shared pacer's delay and connection limits without a nested retry loop.
// The caller checks the final API result and resolves synchronous or async URLs.
func (f *Fs) requestLink(ctx context.Context, cached bool, request any, result *api.DownloadResponse) error {
	const path = "/1/clouddrive/file/download"
	if !cached {
		return f.callJSON(ctx, http.MethodPost, path, nil, request, result)
	}
	opts := rest.Opts{Method: http.MethodPost, Path: path, Parameters: apiParameters(nil)}
	transportLeft := max(0, fs.GetConfig(ctx).LowLevelRetries-1)
	for attempt := 1; ; attempt++ {
		if err := ctx.Err(); err != nil {
			return err
		}
		var again bool
		err := f.pacer.CallNoRetry(func() (bool, error) {
			if err := ctx.Err(); err != nil {
				return false, err
			}
			*result = api.DownloadResponse{}
			resp, err := f.srv.CallJSON(ctx, &opts, request, result)
			if resp != nil && (len(resp.Header.Values("Retry-After")) > 0 ||
				len(resp.Header.Values("WWW-Authenticate")) > 0 || len(resp.Header.Values("Proxy-Authenticate")) > 0) {
				return false, err
			}
			if linkSizeResponse(resp, result, err) {
				again = true
				return false, err
			}
			retry, err := f.shouldRetry(ctx, resp, err)
			if retry && transportLeft > 0 {
				again = true
				transportLeft--
			}
			return retry, err
		})
		if !again || attempt >= maxCachedLinkCalls {
			return err
		}
	}
}

// A response with an error payload, authentication challenge, or server
// backoff is not evidence of a transient transport failure.
func emptyGateway(resp *http.Response) bool {
	return resp != nil && (resp.StatusCode == 502 || resp.StatusCode == 503 || resp.StatusCode == 504) &&
		resp.ContentLength == 0 && resp.Header.Get("Retry-After") == "" &&
		resp.Header.Get("WWW-Authenticate") == "" && resp.Header.Get("Proxy-Authenticate") == ""
}

func interrupted(err error) bool {
	var timeout net.Error
	return errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) ||
		errors.Is(err, syscall.ECONNRESET) || errors.Is(err, syscall.EPIPE) ||
		errors.As(err, &timeout) && timeout.Timeout()
}

// RFC 9110 entity-tag: a single, strong, opaque, quoted value. Never use
// Last-Modified or length alone as proof of representation identity.
func strongTag(h http.Header) string {
	tags := h.Values("ETag")
	if len(tags) != 1 {
		return ""
	}
	tag := tags[0]
	if len(tag) < 2 || tag[0] != '"' || tag[len(tag)-1] != '"' {
		return ""
	}
	for i := 1; i < len(tag)-1; i++ {
		b := tag[i]
		if b < 0x21 || b == 0x22 || b == 0x7f {
			return ""
		}
	}
	return tag
}

func sameResumeScheme(initialURL, nextURL string) bool {
	a, errA := url.Parse(initialURL)
	b, errB := url.Parse(nextURL)
	if errA != nil || errB != nil || a.Host == "" || b.Host == "" {
		return false
	}
	sa := strings.ToLower(a.Scheme)
	sb := strings.ToLower(b.Scheme)
	if (sa != "http" && sa != "https") || (sb != "http" && sb != "https") {
		return false
	}
	if sa == "https" && sb != "https" {
		return false
	}
	return true
}

func incomplete(why string) error {
	return fserrors.NoLowLevelRetryError(fmt.Errorf("QuarkFS incomplete read: %s", why))
}

// transientReadError marks pure transport failures (where no version mismatch,
// range corruption, or policy refusal occurred) so the VFS cache does not
// discard previously verified byte ranges of the file.
type transientReadError struct {
	err error
}

func (e transientReadError) Error() string        { return e.err.Error() }
func (e transientReadError) Unwrap() error        { return e.err }
func (e transientReadError) QuarkFSTransient() bool { return true }

func transientIncomplete(why string) error {
	return fserrors.NoLowLevelRetryError(transientReadError{
		err: fmt.Errorf("QuarkFS incomplete read: %s", why),
	})
}

func retryBackoff(attempt int) time.Duration {
	if attempt <= 0 {
		return 0
	}
	shift := min(attempt-1, 4)
	delay := time.Duration(1<<shift) * 100 * time.Millisecond
	if delay > 1200*time.Millisecond {
		return 1200 * time.Millisecond
	}
	return delay
}

type verifiedReader struct {
	object                   *Object
	mu                       sync.Mutex
	ctx                      context.Context
	cancel                   context.CancelFunc
	srv                      *rest.Client
	url                      string
	fromCache                bool
	refreshedLink            bool
	options                  []fs.OpenOption
	ranged                   bool
	first, next, last, total int64
	tag, target              string
	calls                    int
	body                     io.ReadCloser
	terminal                 error
	meter                    *bodySpeedMeter
	measured                 bool // the current request is long enough to measure
	started                  bool // the current body has returned its first bytes
}

func (o *Object) openVerified(ctx context.Context, options ...fs.OpenOption) (io.ReadCloser, error) {
	// Normalize a copy, preserving caller-owned options across independent seeks.
	opts := append([]fs.OpenOption(nil), options...)
	fs.FixRangeOption(opts, o.size)
	r := &verifiedReader{object: o, srv: rest.NewClient(o.fs.client), last: o.size - 1, total: o.size, meter: quarkFSBodySpeed}
	for _, option := range opts {
		if span, ok := option.(*fs.RangeOption); ok {
			if r.ranged {
				return nil, incomplete("multiple ranges")
			}
			r.ranged = true
			r.first, r.last = span.Start, min(span.End, o.size-1)
			continue
		}
		key, _ := option.Header()
		switch strings.ToLower(strings.TrimPrefix(key, "*")) {
		case "if-match", "if-range", "range", "accept-encoding":
			return nil, incomplete("conflicting range headers")
		}
		r.options = append(r.options, option)
	}
	if r.first < 0 || r.last < r.first {
		return nil, incomplete("invalid range")
	}
	if err := ctx.Err(); err != nil {
		return nil, fserrors.NoLowLevelRetryError(err)
	}
	rawURL, fromCache, err := o.fs.cachedDownloadURLForRead(ctx, o.id, o.cachedRead)
	if err != nil {
		return nil, fserrors.NoLowLevelRetryError(err)
	}
	r.url = rawURL
	r.fromCache = fromCache
	r.next = r.first
	r.ctx, r.cancel = context.WithCancel(ctx)
	if err = r.connect(); err != nil {
		r.cancel()
		return nil, err
	}
	return r, nil
}

// The content budget spans opening, any interrupted reads, and reconnecting.
// Use the existing pacer only for pacing: no nested retry loop.
func (r *verifiedReader) connect() error {
	for r.calls < maxContentCalls {
		if r.calls > 0 {
			select {
			case <-r.ctx.Done():
				return fserrors.NoLowLevelRetryError(r.ctx.Err())
			case <-time.After(retryBackoff(r.calls)):
			}
		}
		if err := r.ctx.Err(); err != nil {
			return fserrors.NoLowLevelRetryError(err)
		}
		headers := map[string]string{"Accept-Encoding": "identity"}
		if r.ranged || r.next > r.first {
			headers["Range"] = fmt.Sprintf("bytes=%d-%d", r.next, r.last)
		}
		if r.next > r.first {
			if r.tag == "" {
				return incomplete("no strong validator")
			}
			headers["If-Match"] = r.tag
		}
		opts := rest.Opts{Method: http.MethodGet, RootURL: r.url, Options: r.options, ExtraHeaders: headers, IgnoreStatus: true}
		r.calls++
		// Do not serialize concurrent multi-stream CDN content GETs behind the Drive API pacer.
		resp, err := r.srv.Call(r.ctx, &opts)
		if err != nil {
			if r.ctx.Err() != nil {
				return fserrors.NoLowLevelRetryError(r.ctx.Err())
			}
			if interrupted(err) {
				continue
			}
			// Never echo a signed download URL or the service's response body.
			return transientIncomplete("content request failed")
		}
		if emptyGateway(resp) {
			_ = resp.Body.Close()
			continue
		}
		if resp.StatusCode == http.StatusForbidden || resp.StatusCode == http.StatusGone {
			r.object.fs.invalidateDownloadURL(r.object.id, r.url)
			if r.fromCache && !r.refreshedLink {
				_ = resp.Body.Close()
				freshURL, _, linkErr := r.object.fs.cachedDownloadURLForRead(r.ctx, r.object.id, r.object.cachedRead)
				if linkErr != nil {
					return fserrors.NoLowLevelRetryError(linkErr)
				}
				r.url = freshURL
				r.fromCache = false
				r.refreshedLink = true
				continue
			}
		} else if resp.StatusCode == http.StatusUnauthorized {
			r.object.fs.invalidateDownloadURL(r.object.id, r.url)
		}
		if err = r.accept(resp); err != nil {
			_ = resp.Body.Close()
			return err
		}
		r.body = resp.Body
		r.measured = r.last-r.next+1 >= speedMinRange
		r.started = false
		return nil
	}
	return transientIncomplete("content retry budget exhausted")
}

func (r *verifiedReader) accept(resp *http.Response) error {
	switch resp.StatusCode {
	case http.StatusPartialContent:
		want := fmt.Sprintf("bytes %d-%d/%d", r.next, r.last, r.total)
		if values := resp.Header.Values("Content-Range"); len(values) != 1 || !strings.EqualFold(values[0], want) {
			return incomplete("range mismatch")
		}
	case http.StatusOK:
		if r.next != 0 || r.last != r.total-1 || len(resp.Header.Values("Content-Range")) != 0 {
			return incomplete("requested interval was not returned")
		}
	case http.StatusPreconditionFailed:
		return incomplete("entity changed")
	default:
		return fserrors.NoLowLevelRetryError(fmt.Errorf("quark content http_status=%d", resp.StatusCode))
	}
	if resp.Uncompressed || (resp.ContentLength >= 0 && resp.ContentLength != r.last-r.next+1) {
		return incomplete("length mismatch")
	}
	if values := resp.Header.Values("Content-Encoding"); len(values) > 1 || len(values) == 1 && !strings.EqualFold(values[0], "identity") {
		return incomplete("unsupported content encoding")
	}
	target := resp.Request.URL.String()
	tag := strongTag(resp.Header)
	if r.next != r.first && (!sameResumeScheme(r.target, target) || tag == "" || tag != r.tag) {
		return incomplete("entity changed")
	}
	if check := r.object.checkVersion; check != nil {
		// Different signed URLs may represent consecutive normal chunks.
		// A strong tag change on the logical object still forbids joining them.
		version := sha256.Sum256([]byte(r.object.id + "\x00" + strings.Join(resp.Header.Values("ETag"), "\n")))
		if !check(fmt.Sprintf("%x", version)) {
			return incomplete("object version changed")
		}
	}
	r.tag, r.target = tag, target
	return nil
}

func (r *verifiedReader) Read(p []byte) (int, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	for {
		if r.terminal != nil {
			return 0, r.terminal
		}
		if r.next > r.last {
			return 0, io.EOF
		}
		if len(p) == 0 {
			return 0, nil
		}
		if err := r.ctx.Err(); err != nil {
			return 0, fserrors.NoLowLevelRetryError(err)
		}
		if r.body == nil {
			if err := r.connect(); err != nil {
				r.terminal = err
				return 0, err
			}
		}
		n, err := r.readBody(p[:min(int64(len(p)), r.last-r.next+1)])
		r.next += int64(n)
		if err == nil || r.next > r.last {
			return n, nil
		}
		// io.Reader may return valid bytes alongside an error. Account for
		// them first and only ever request the still-missing suffix.
		_ = r.body.Close()
		r.body = nil
		switch {
		case r.ctx.Err() != nil:
			r.terminal = fserrors.NoLowLevelRetryError(r.ctx.Err())
		case !interrupted(err):
			r.terminal = transientIncomplete("content stream failed")
		case r.next != r.first && r.tag == "":
			r.terminal = incomplete("no strong validator")
		case r.calls >= maxContentCalls:
			r.terminal = transientIncomplete("content retry budget exhausted")
		}
		if n > 0 || r.terminal != nil {
			return n, r.terminal
		}
	}
}

// The first read of a body also waits for the server to start sending, so it
// is left out of the measurement as a whole.
func (r *verifiedReader) readBody(p []byte) (int, error) {
	if !r.measured || !r.started {
		n, err := r.body.Read(p)
		r.started = r.started || n > 0
		return n, err
	}
	read := r.meter.begin()
	n, err := r.body.Read(p)
	r.meter.end(read, n, r.ctx.Err() != nil)
	return n, err
}

func (r *verifiedReader) Close() error {
	r.cancel() // unblock a read or backoff before acquiring its lock
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.body == nil {
		return nil
	}
	err := r.body.Close()
	r.body = nil
	return err
}
