package roster

import (
	"encoding/base64"
	"strings"
	"testing"
)

const (
	idA = "0b7e4c1d-9a2f-4e68-b3c5-71d0a9e2f845"
	idB = "c3e9a7f1-5d2b-4b84-a6e0-9f1c8d3b2a57"
)

var key = base64.RawURLEncoding.EncodeToString(make([]byte, 32))

func dev(id, extra string) string {
	return `{"id":"` + id + `","user_id":"` + idA + `","display_name":"Alex","device_name":"Phone","admin":true,"ed25519":"` +
		key + `","x25519":"` + key + `"` + extra + `}`
}

func payload(head string, devices ...string) []byte {
	return []byte(`{` + head + `,"devices":[` + strings.Join(devices, ",") + `]}`)
}

const head = `"format":1,"version":2,"issued_at":5`

func TestParse(t *testing.T) {
	r, err := Parse(payload(head, dev(idA, ""), dev(idB, "")))
	if err != nil || r.Version != 2 || len(r.Devices) != 2 {
		t.Fatalf("valid roster: %+v %v", r, err)
	}
	if d, ok := r.Find(idB); !ok || !d.Admin || len(d.Ed25519) != 32 {
		t.Errorf("Find = %+v %v", d, ok)
	}

	bad := map[string][]byte{
		"format 3":        payload(`"format":3,"version":2,"issued_at":5`, dev(idA, "")),
		"version 0":       payload(`"format":1,"version":0,"issued_at":5`, dev(idA, "")),
		"no issued_at":    payload(`"format":1,"version":2`, dev(idA, "")),
		"duplicate id":    payload(head, dev(idA, ""), dev(idA, "")),
		"unsorted":        payload(head, dev(idB, ""), dev(idA, "")),
		"uppercase id":    payload(head, dev(strings.ToUpper(idA), "")),
		"unknown field":   payload(head, dev(idA, `,"x":1`)),
		"unknown top":     payload(head+`,"x":1`, dev(idA, "")),
		"short key":       []byte(strings.Replace(string(payload(head, dev(idA, ""))), key, "AAAA", 1)),
		"empty name":      []byte(strings.Replace(string(payload(head, dev(idA, ""))), `"Phone"`, `" "`, 1)),
		"Admin key":       []byte(strings.Replace(string(payload(head, dev(idA, ""))), `"admin"`, `"Admin"`, 1)),
		"duplicate admin": payload(head, dev(idA, `,"admin":false`)),
		"missing admin":   []byte(strings.Replace(string(payload(head, dev(idA, ""))), `"admin":true,`, ``, 1)),
		"devices null":    []byte(`{` + head + `,"devices":null}`),
		"devices missing": []byte(`{` + head + `}`),
		"no devices":      payload(head),
		"no admin":        []byte(strings.Replace(string(payload(head, dev(idA, ""))), `"admin":true`, `"admin":false`, 1)),
		"control char":    []byte(strings.Replace(string(payload(head, dev(idA, ""))), `"Phone"`, `"Ph\u0007one"`, 1)),
		"Version key":     []byte(strings.Replace(string(payload(head, dev(idA, ""))), `"version"`, `"Version"`, 1)),
		"trailing data":   append(payload(head, dev(idA, "")), []byte(` {}`)...),
		"not an object":   []byte(`[]`),
		"empty":           nil,
		"padded key":      []byte(strings.Replace(string(payload(head, dev(idA, ""))), key, key+"=", 1)),
		"standard base64": []byte(strings.Replace(string(payload(head, dev(idA, ""))), key, strings.Repeat("+", 43), 1)),
	}
	for name, p := range bad {
		t.Run(name, func(t *testing.T) {
			if _, err := Parse(p); err == nil {
				t.Fatal("accepted")
			}
		})
	}
}

const head2 = `"format":2,"version":2,"issued_at":5`

// payload2 is a format 2 payload with one device per user (idA's user is idA, idB's is idB).
func payload2(phones string) []byte {
	devB := strings.Replace(dev(idB, ""), `"user_id":"`+idA, `"user_id":"`+idB, 1)
	return []byte(`{` + head2 + `,"devices":[` + dev(idA, "") + `,` + devB + `]` + phones + `}`)
}

func TestParseFormat1HasNoPhones(t *testing.T) {
	r, err := Parse(payload(head, dev(idA, "")))
	if err != nil || r.Phones != nil {
		t.Fatalf("format 1: Phones = %v, err = %v", r.Phones, err)
	}
}

func TestParseFormat2(t *testing.T) {
	r, err := Parse(payload2(`,"phones":{"` + idA + `":"+15555550100","` + idB + `":"+441234567"}`))
	if err != nil || r.Version != 2 || len(r.Devices) != 2 {
		t.Fatalf("valid format 2: %+v %v", r, err)
	}
	if len(r.Phones) != 2 || r.Phones[idA] != "+15555550100" || r.Phones[idB] != "+441234567" {
		t.Errorf("Phones = %v", r.Phones)
	}
	// 7 and 15 digits are the bounds.
	if _, err := Parse(payload2(`,"phones":{"` + idA + `":"+1234567"}`)); err != nil {
		t.Errorf("7 digits: %v", err)
	}
	if _, err := Parse(payload2(`,"phones":{"` + idA + `":"+123456789012345"}`)); err != nil {
		t.Errorf("15 digits: %v", err)
	}

	phone := func(v string) string { return `,"phones":{"` + idA + `":` + v + `}` }
	idC := "5f0c2d8e-1b3a-4c7d-9e6f-a2b4c6d8e0f1"
	bad := []struct {
		name string
		p    []byte
		want string // in the error, so a row cannot pass by failing on another rule
	}{
		{"format 1 with phones", []byte(strings.Replace(string(payload2(phone(`"+15555550100"`))), `"format":2`, `"format":1`, 1)), `unexpected key "phones"`},
		{"format 2 without phones", payload2(""), `missing key "phones"`},
		{"empty phones", payload2(`,"phones":{}`), `phones: empty`},
		{"phones null", payload2(`,"phones":null`), `null value for "phones"`},
		{"phones not an object", payload2(`,"phones":["+15555550100"]`), `phones: not a JSON object`},
		{"unknown key", payload2(phone(`"+15555550100"`) + `,"x":1`), `unexpected key "x"`},
		{"number not a string", payload2(phone(`15555550100`)), `phones: bad number`},
		{"leading 0", payload2(phone(`"+05555550100"`)), `phones: bad number`},
		{"too short", payload2(phone(`"+123456"`)), `phones: bad number`},
		{"too long", payload2(phone(`"+1234567890123456"`)), `phones: bad number`},
		{"non-ASCII digits", payload2(phone(`"+1555555١100"`)), `phones: bad number`},
		{"escaped non-ASCII digit", payload2(phone(`"+1555555\u0661100"`)), `phones: bad number`},
		{"fullwidth digit", payload2(phone(`"+1555555０100"`)), `phones: bad number`},
		{"missing +", payload2(phone(`"15555550100"`)), `phones: bad number`},
		{"spaces", payload2(phone(`"+1 555 555 0100"`)), `phones: bad number`},
		{"trailing newline", payload2(phone(`"+15555550100\n"`)), `phones: bad number`},
		{"empty number", payload2(phone(`""`)), `phones: bad number`},
		{"uppercase uuid key", payload2(`,"phones":{"` + strings.ToUpper(idA) + `":"+15555550100"}`), `phones: invalid key`},
		{"non-uuid key", payload2(`,"phones":{"alex":"+15555550100"}`), `phones: invalid key`},
		{"key not a listed user", payload2(`,"phones":{"` + idC + `":"+15555550100"}`), `is not a listed user`},
		// Device idB belongs to user idA, so idB is a device id but not a user id.
		{"key is a device id not a user id", payload(head2+`,"phones":{"`+idB+`":"+15555550100"}`, dev(idA, ""), dev(idB, "")), `is not a listed user`},
		{"duplicate key", payload2(`,"phones":{"` + idA + `":"+15555550100","` + idA + `":"+15555550101"}`), `phones: duplicate key`},
		{"Phones key", []byte(strings.Replace(string(payload2(phone(`"+15555550100"`))), `"phones"`, `"Phones"`, 1)), `unexpected key "Phones"`},
		{"format 3", []byte(strings.Replace(string(payload2(phone(`"+15555550100"`))), `"format":2`, `"format":3`, 1)), `unsupported format 3`},
		{"format as string", []byte(strings.Replace(string(payload2(phone(`"+15555550100"`))), `"format":2`, `"format":"2"`, 1)), `cannot unmarshal`},
		// The loose format read takes the last "format"; StrictObject then rejects the payload.
		{"repeated format", []byte(strings.Replace(string(payload2(phone(`"+15555550100"`))), `"format":2`, `"format":1,"format":2`, 1)), `duplicate key "format"`},
		{"Format key", []byte(strings.Replace(string(payload2(phone(`"+15555550100"`))), `"format":2`, `"Format":2,"format":1`, 1)), `unexpected key "Format"`},
		{"format 2.0", []byte(strings.Replace(string(payload2(phone(`"+15555550100"`))), `"format":2`, `"format":2.0`, 1)), `cannot unmarshal`},
	}
	for _, c := range bad {
		t.Run(c.name, func(t *testing.T) {
			if _, err := Parse(c.p); err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("err = %v, want it to contain %q", err, c.want)
			}
		})
	}
}
