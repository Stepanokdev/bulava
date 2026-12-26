package main

import (
	"encoding/json"
	"testing"
	"time"
)

// Every card carries the time its counts were read, so one nobody updates any more can say since
// when — set by the relay's own clock, whatever the Mac sent.
func TestEveryActivityPushSaysWhenItWasRead(t *testing.T) {
	now := time.Unix(1_798_200_000, 0)
	for _, event := range []string{"start", "update", "end"} {
		var sent struct {
			APS struct {
				State map[string]any `json:"content-state"`
			} `json:"aps"`
		}
		push := activityPayload(event, shiftState{Working: 1, Waiting: 2, Ready: 3, At: 5}, now)
		if err := json.Unmarshal(push, &sent); err != nil {
			t.Fatal(err)
		}
		if got := sent.APS.State["at"]; got != float64(now.Unix()) {
			t.Fatalf("%s: at = %v", event, got)
		}
		if sent.APS.State["waiting"] != float64(2) || sent.APS.State["ready"] != float64(3) {
			t.Fatalf("%s: counts lost: %v", event, sent.APS.State)
		}
	}
}
