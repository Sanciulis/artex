package agent

import "testing"

func TestFromEnvContextWindow(t *testing.T) {
	t.Setenv("ARTEX_LLM_PROVIDER", "openai")
	t.Setenv("OPENAI_API_KEY", "local")
	for value, want := range map[string]int{
		"":     defaultWindowK * 1000,
		"abc":  defaultWindowK * 1000,
		"-5":   defaultWindowK * 1000,
		"8":    minWindowK * 1000,
		"64":   64_000,
		"9999": maxWindowK * 1000,
	} {
		t.Setenv("ARTEX_LLM_CONTEXT_K", value)
		c, ok := FromEnv()
		if !ok || c.CompactionWindow() != want {
			t.Errorf("ARTEX_LLM_CONTEXT_K=%q: window=%d ok=%v, want %d", value, c.CompactionWindow(), ok, want)
		}
	}
}
