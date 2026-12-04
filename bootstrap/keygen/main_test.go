package main

import (
	"bytes"
	"crypto/mldsa"
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"
)

var pairNames = []string{
	"appserv_signing:appserv_verification",
	"admin_private:admin_public",
	"dataserv_signing:dataserv_verification",
	"gcserv_signing:gcserv_verification",
	"blockserv_signing:blockserv_verification",
	"dashboard_signing:dashboard_verification",
	"provider2dashboard_signing:provider2dashboard_verification",
}

func decode(t *testing.T, s string) []byte {
	t.Helper()
	b, err := base64.StdEncoding.DecodeString(s)
	if err != nil {
		t.Fatalf("base64: %v", err)
	}
	return b
}

func keys(t *testing.T) map[string]string {
	t.Helper()
	var buf bytes.Buffer
	if err := run(&buf); err != nil {
		t.Fatalf("run: %v", err)
	}
	var m map[string]string
	if err := json.Unmarshal(buf.Bytes(), &m); err != nil {
		t.Fatalf("json: %v", err)
	}
	return m
}

func TestMLDSA44Pairs(t *testing.T) {
	m := keys(t)
	for _, n := range pairNames {
		privName, pubName, _ := strings.Cut(n, ":")
		priv, pub := m[privName], m[pubName]
		if !strings.HasPrefix(priv, mldsa44Prefix) {
			t.Fatalf("%s: missing %q tag", privName, mldsa44Prefix)
		}
		seed := decode(t, strings.TrimPrefix(priv, mldsa44Prefix))
		if len(seed) != mldsa.PrivateKeySize {
			t.Fatalf("%s: seed size %d", privName, len(seed))
		}
		pubBytes := decode(t, pub)
		if len(pubBytes) != 1312 {
			t.Fatalf("%s: public size %d", pubName, len(pubBytes))
		}
		sk, err := mldsa.NewPrivateKey(mldsa.MLDSA44(), seed)
		if err != nil {
			t.Fatalf("%s: %v", privName, err)
		}
		if !bytes.Equal(sk.PublicKey().Bytes(), pubBytes) {
			t.Fatalf("%s: public key does not match seed", pubName)
		}
		if _, err := mldsa.NewPublicKey(mldsa.MLDSA44(), pubBytes); err != nil {
			t.Fatalf("%s: %v", pubName, err)
		}
	}
}

func TestSharedFields(t *testing.T) {
	m := keys(t)
	for _, k := range []string{"dashboard_hmac", "api_master"} {
		if len(decode(t, m[k])) != 32 {
			t.Fatalf("%s: want 32 bytes", k)
		}
	}
	if len(m) != 16 {
		t.Fatalf("field count %d, want 16", len(m))
	}
}
