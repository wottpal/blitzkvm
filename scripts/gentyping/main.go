// Command gentyping writes the iPhone app's typing tables for PCs, one per
// JetKVM keyboard layout: which key presses type each character
// (pkg/input's tables, which follow Windows). scripts/gentyping.swift writes
// the ones for Macs in the same format.
//
//	make typing
package main

import (
	"encoding/json"
	"log"
	"os"

	"github.com/wottpal/blitzkvm/pkg/input"
)

type table struct {
	Name    string             `json:"name"`
	Strokes map[string][][]int `json:"strokes"`
}

func main() {
	out := map[string]table{}
	for _, layout := range input.SupportedKeyboardLayouts() {
		t := table{Name: layout.Label, Strokes: map[string][][]int{}}
		for r, strokes := range input.TypingTable(layout.Code) {
			keys := make([][]int, 0, len(strokes))
			for _, s := range strokes {
				keys = append(keys, []int{int(s.HID), int(s.Modifiers)})
			}
			t.Strokes[string(r)] = keys
		}
		if len(t.Strokes) > 0 {
			out[layout.Code] = t
		}
	}
	enc := json.NewEncoder(os.Stdout)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(out); err != nil {
		log.Fatal(err)
	}
}
