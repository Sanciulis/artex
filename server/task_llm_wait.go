package server

import (
	"regexp"
	"strconv"
	"strings"
	"time"
)

// A router in front of several free providers (FreeLLMAPI) answers 429 with the
// moment its first paused key comes back. The normal retries are over within
// seconds, so without waiting for that moment the intent ends as blocked.
const (
	maxRateLimitWait  = 5 * time.Minute  // longest single wait; a later reset is reported as an error
	maxRateLimitTotal = 15 * time.Minute // per logical request, however many waits it takes
)

var (
	retryAtPattern = regexp.MustCompile(`"retryAtMs"\s*:\s*(\d{10,16})`)
	// rateLimitGrace is added to the announced moment. A variable so tests can shorten it.
	rateLimitGrace = 5 * time.Second
)

// rateLimitWait returns how long to wait before replaying a request that got a 429
// with an announced reset, given how long it has already waited.
func rateLimitWait(err error, now time.Time, waited time.Duration) (time.Duration, bool) {
	if err == nil || !strings.Contains(err.Error(), "status 429") || isQuotaExhaustedError(err) {
		return 0, false
	}
	match := retryAtPattern.FindStringSubmatch(err.Error())
	if match == nil {
		return 0, false
	}
	at, parseErr := strconv.ParseInt(match[1], 10, 64)
	if parseErr != nil {
		return 0, false
	}
	wait := max(time.UnixMilli(at).Sub(now), 0) + rateLimitGrace
	if wait > maxRateLimitWait || waited+wait > maxRateLimitTotal {
		return 0, false
	}
	return wait, true
}
