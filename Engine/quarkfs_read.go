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
	maxContentCalls = 3
	// One cached WebDAV read in 1.2.2 made up to 12 link requests in
	// the loopback fixture. Keep one budget, including the first call.
	maxCachedLinkCalls = 12
)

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

func incomplete(why string) error {
	return fserrors.NoLowLevelRetryError(fmt.Errorf("QuarkFS incomplete read: %s", why))
}

type verifiedReader struct {
	object                   *Object
	mu                       sync.Mutex
	ctx                      context.Context
	cancel                   context.CancelFunc
	srv                      *rest.Client
	pacer                    *fs.Pacer
	url                      string
	options                  []fs.OpenOption
	ranged                   bool
	first, next, last, total int64
	tag, target              string
	calls                    int
	body                     io.ReadCloser
	terminal                 error
}

func (o *Object) openVerified(ctx context.Context, options ...fs.OpenOption) (io.ReadCloser, error) {
	// Normalize a copy, preserving caller-owned options across independent seeks.
	opts := append([]fs.OpenOption(nil), options...)
	fs.FixRangeOption(opts, o.size)
	r := &verifiedReader{object: o, srv: rest.NewClient(o.fs.client), pacer: o.fs.pacer, last: o.size - 1, total: o.size}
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
	url, err := o.fs.downloadURLForRead(ctx, o.id, o.cachedRead)
	if err != nil {
		return nil, fserrors.NoLowLevelRetryError(err)
	}
	r.url = url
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
			case <-time.After(time.Duration(r.calls) * 100 * time.Millisecond):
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
		var resp *http.Response
		err := r.pacer.CallNoRetry(func() (bool, error) {
			var callErr error
			resp, callErr = r.srv.Call(r.ctx, &opts)
			return false, callErr
		})
		if err != nil {
			if r.ctx.Err() != nil {
				return fserrors.NoLowLevelRetryError(r.ctx.Err())
			}
			if interrupted(err) {
				continue
			}
			// Never echo a signed download URL or the service's response body.
			return incomplete("content request failed")
		}
		if emptyGateway(resp) {
			_ = resp.Body.Close()
			continue
		}
		if err = r.accept(resp); err != nil {
			_ = resp.Body.Close()
			return err
		}
		r.body = resp.Body
		return nil
	}
	return incomplete("content retry budget exhausted")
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
	if r.next != r.first && (target != r.target || tag == "" || tag != r.tag) {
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
		n, err := r.body.Read(p[:min(int64(len(p)), r.last-r.next+1)])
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
			r.terminal = incomplete("content stream failed")
		case r.next != r.first && r.tag == "":
			r.terminal = incomplete("no strong validator")
		case r.calls >= maxContentCalls:
			r.terminal = incomplete("content retry budget exhausted")
		}
		if n > 0 || r.terminal != nil {
			return n, r.terminal
		}
	}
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
