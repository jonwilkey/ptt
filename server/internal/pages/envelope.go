package pages

import (
	"encoding/json"
	"errors"
	"fmt"
	"slices"

	"github.com/jonwilkey/ptt/server/internal/wire"
)

const (
	// EnvelopeFormat is the talk page's envelope payload format.
	EnvelopeFormat = 1
	// EnvelopeFormatKind is the call or text page's format: format 1 plus `kind` (section 7).
	EnvelopeFormatKind = 2
	// WrappedKeyBytes is an HPKE-wrapped session key: enc(32) || ct(32+16).
	WrappedKeyBytes = 80
	// maxRecipients bounds the keys map. A family has a handful of phones; the limit keeps a
	// crafted envelope from fanning out (the 4096-byte push limit bites well before this).
	maxRecipients = 64
)

// Page levels.
const (
	LevelNormal = "normal"
	LevelUrgent = "urgent"
)

// Kind is what a page asks of its recipient (ADR 0022): talk opens a voice session; call and
// text hand off to the phone's dialer or SMS app.
type Kind string

// Page kinds.
const (
	KindTalk Kind = "talk"
	KindCall Kind = "call"
	KindText Kind = "text"
)

// EndsOnAnswer reports whether the first answer ends the page at once: no session follows a call
// or text page (protocol section 6).
func (k Kind) EndsOnAnswer() bool {
	return k == KindCall || k == KindText
}

// Envelope is a parsed page envelope payload (docs/protocol.md section 7). The server never
// verifies the signature or decrypts the keys; it only reads who the page is for.
type Envelope struct {
	PageID     string
	SessionID  string
	FromDevice string
	ToUser     string
	Level      string
	CreatedAt  int64
	// Kind is KindTalk for format 1, and the payload's `kind` (call or text) for format 2.
	Kind Kind
	// Keys are the recipient device ids, sorted. Their wrapped keys were checked for size only.
	Keys []string
}

// envelopeKeys are format 1's fields; envelopeKeysKind are format 2's: the same plus "kind".
var (
	envelopeKeys     = []string{"format", "page_id", "session_id", "from_device", "to_user", "level", "created_at", "keys"}
	envelopeKeysKind = append(slices.Clone(envelopeKeys), "kind")
)

// ParseEnvelope strictly parses the envelope payload: exact, case-sensitive field names with
// no duplicate, unknown, missing or null field and no trailing data; `keys` an object whose
// keys are canonical device ids (no duplicates) and whose values are strict b64u of exactly 80
// bytes. Format 1 is a talk page; format 2 adds `kind`, which must be call or text. A lenient
// parse here could disagree with the phones about what the sender signed.
func ParseEnvelope(payload []byte) (Envelope, error) {
	top, err := wire.StrictMap(payload, func(k string) bool { return slices.Contains(envelopeKeysKind, k) })
	if err != nil {
		return Envelope{}, fmt.Errorf("envelope payload: %w", err)
	}
	var format int64
	if raw, ok := top["format"]; !ok {
		return Envelope{}, errors.New(`envelope payload: missing key "format"`)
	} else if err := json.Unmarshal(raw, &format); err != nil {
		return Envelope{}, fmt.Errorf("envelope payload: format: %w", err)
	}
	want := envelopeKeys
	switch format {
	case EnvelopeFormat:
	case EnvelopeFormatKind:
		want = envelopeKeysKind
	default:
		return Envelope{}, fmt.Errorf("envelope payload: unsupported format %d", format)
	}
	for _, k := range want {
		if _, ok := top[k]; !ok {
			return Envelope{}, fmt.Errorf("envelope payload: missing key %q", k)
		}
	}
	if len(top) != len(want) {
		return Envelope{}, fmt.Errorf("envelope payload: unexpected key for format %d", format)
	}

	env := Envelope{Kind: KindTalk}
	type field struct {
		name string
		dst  any
	}
	fields := []field{
		{"page_id", &env.PageID}, {"session_id", &env.SessionID},
		{"from_device", &env.FromDevice}, {"to_user", &env.ToUser}, {"level", &env.Level},
		{"created_at", &env.CreatedAt},
	}
	if format == EnvelopeFormatKind {
		fields = append(fields, field{"kind", &env.Kind})
	}
	for _, f := range fields {
		if err := json.Unmarshal(top[f.name], f.dst); err != nil {
			return Envelope{}, fmt.Errorf("envelope payload: %s: %w", f.name, err)
		}
	}
	// Talk is not allowed in format 2: a talk page always uses format 1, so it still reaches apps
	// that predate format 2.
	if format == EnvelopeFormatKind && !env.Kind.EndsOnAnswer() {
		return Envelope{}, errors.New("envelope payload: format 2 kind must be call or text")
	}
	for name, id := range map[string]string{
		"page_id": env.PageID, "session_id": env.SessionID, "from_device": env.FromDevice, "to_user": env.ToUser,
	} {
		if !wire.ValidUUID(id) {
			return Envelope{}, fmt.Errorf("envelope payload: %s is not a canonical uuid", name)
		}
	}
	if env.Level != LevelNormal && env.Level != LevelUrgent {
		return Envelope{}, errors.New("envelope payload: bad level")
	}
	if env.CreatedAt <= 0 {
		return Envelope{}, errors.New("envelope payload: created_at must be positive")
	}

	keys, err := wire.StrictMap(top["keys"], wire.ValidUUID)
	if err != nil {
		return Envelope{}, fmt.Errorf("envelope payload: keys: %w", err)
	}
	if len(keys) == 0 || len(keys) > maxRecipients {
		return Envelope{}, errors.New("envelope payload: keys must have 1 to 64 entries")
	}
	for id, raw := range keys {
		var s string
		if err := json.Unmarshal(raw, &s); err != nil {
			return Envelope{}, fmt.Errorf("envelope payload: keys: value is not a string: %w", err)
		}
		if _, ok := wire.DecodeB64u(s, WrappedKeyBytes); !ok {
			return Envelope{}, errors.New("envelope payload: keys: bad wrapped key")
		}
		env.Keys = append(env.Keys, id)
	}
	slices.Sort(env.Keys)
	return env, nil
}
