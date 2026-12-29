package quark

import (
	"slices"
	"strings"

	"github.com/rclone/rclone/fs"
	"golang.org/x/net/http/httpguts"
)

// logLoginRenewal tells QuarkFS that Quark replaced parts of the login. The
// log is shown to the user and may be shared, so it carries names only.
func logLoginRenewal(before, after string) {
	if names := changedCookieNames(before, after); len(names) > 0 {
		fs.Logf(nil, "QuarkFS login renewed: names=%s", strings.Join(names, ","))
	}
}

// changedCookieNames returns the sorted names that were added, removed or
// given another value. A part that is not a plain name=value pair is ignored:
// it could be a piece of a value.
func changedCookieNames(before, after string) []string {
	old, current := cookieValues(before), cookieValues(after)
	var names []string
	for name, values := range current {
		if !slices.Equal(values, old[name]) {
			names = append(names, name)
		}
	}
	for name := range old {
		if _, ok := current[name]; !ok {
			names = append(names, name)
		}
	}
	slices.Sort(names)
	return names
}

func cookieValues(header string) map[string][]string {
	values := make(map[string][]string)
	for part := range strings.SplitSeq(header, ";") {
		name, value, ok := strings.Cut(part, "=")
		name = strings.TrimSpace(name)
		if ok && httpguts.ValidHeaderFieldName(name) {
			values[name] = append(values[name], strings.TrimSpace(value))
		}
	}
	return values
}
