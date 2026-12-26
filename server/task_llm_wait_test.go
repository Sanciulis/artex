package server

import (
	"context"
	"errors"
	"fmt"
	"iter"
	"testing"
	"time"

	"github.com/Autumn-27/norma/llm"
)

func rateLimited(at time.Time) error {
	return fmt.Errorf(`openai: status 429: {"error":{"message":"3 keys are paused by provider free limits","code":"rate_limit_exceeded","retryAtMs":%d,"cause":"chain_exhausted"}}`, at.UnixMilli())
}

func TestRateLimitWait(t *testing.T) {
	now := time.Now().Truncate(time.Millisecond)
	for name, tt := range map[string]struct {
		err    error
		waited time.Duration
		want   time.Duration
		ok     bool
	}{
		"announced reset":    {rateLimited(now.Add(time.Minute)), 0, time.Minute + rateLimitGrace, true},
		"reset already past": {rateLimited(now.Add(-time.Minute)), 0, rateLimitGrace, true},
		"reset too far":      {rateLimited(now.Add(time.Hour)), 0, 0, false},
		"total used up":      {rateLimited(now.Add(time.Minute)), maxRateLimitTotal, 0, false},
		"no announced reset": {errors.New("openai: status 429: slow down"), 0, 0, false},
		"another status":     {errors.New(`openai: status 502: {"retryAtMs":1798257417798}`), 0, 0, false},
		"no error":           {nil, 0, 0, false},
	} {
		if got, ok := rateLimitWait(tt.err, now, tt.waited); got != tt.want || ok != tt.ok {
			t.Errorf("%s: got %v %v, want %v %v", name, got, ok, tt.want, tt.ok)
		}
	}
}

// limitedProvider answers 429 with a past reset until it has failed enough times.
type limitedProvider struct{ calls, failures int }

func (p *limitedProvider) next() error {
	p.calls++
	if p.calls <= p.failures {
		return rateLimited(time.Now().Add(-time.Second))
	}
	return nil
}

func (p *limitedProvider) Stream(context.Context, llm.CompletionRequest) iter.Seq2[llm.StreamEvent, error] {
	return func(yield func(llm.StreamEvent, error) bool) {
		if err := p.next(); err != nil {
			yield(llm.StreamEvent{}, err)
			return
		}
		yield(llm.StreamEvent{Type: llm.SETextDelta, Text: "ok"}, nil)
	}
}

func (p *limitedProvider) Complete(context.Context, llm.CompletionRequest) (llm.Message, string, llm.Usage, error) {
	return llm.Message{}, "", llm.Usage{}, p.next()
}

func TestTaskLLMWaitsForAnnouncedReset(t *testing.T) {
	old := rateLimitGrace
	rateLimitGrace = time.Millisecond
	defer func() { rateLimitGrace = old }()
	// More failures than the normal retries allow.
	failures := sameProviderStreamRetries + 3
	hooksFor := func(p *limitedProvider) taskLLMStreamHooks {
		return taskLLMStreamHooks{current: func() (taskLLMSelection, error) { return taskLLMSelection{provider: p}, nil }}
	}
	stream := &limitedProvider{failures: failures}
	events, err := collectTaskLLMStream(streamTaskLLM(context.Background(), "7", llm.CompletionRequest{}, hooksFor(stream)))
	if err != nil || len(events) != 1 || stream.calls != failures+1 {
		t.Fatalf("stream: events=%v calls=%d err=%v", events, stream.calls, err)
	}
	complete := &limitedProvider{failures: failures}
	if _, _, _, err := completeTaskLLM(context.Background(), "7", llm.CompletionRequest{}, hooksFor(complete)); err != nil || complete.calls != failures+1 {
		t.Fatalf("complete: calls=%d err=%v", complete.calls, err)
	}

	rateLimitGrace = time.Minute
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	started := time.Now()
	paused := &limitedProvider{failures: 1}
	if _, err := collectTaskLLMStream(streamTaskLLM(ctx, "7", llm.CompletionRequest{}, hooksFor(paused))); err == nil || time.Since(started) > 5*time.Second || paused.calls != 1 {
		t.Fatalf("a pause must end the wait: calls=%d err=%v", paused.calls, err)
	}
}
