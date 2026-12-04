package main

import (
	"bytes"
	"crypto/ed25519"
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

func keysFor(t *testing.T, alg string) map[string]string {
	t.Helper()
	var buf bytes.Buffer
	if err := run(&buf, []string{"--alg", alg}); err != nil {
		t.Fatalf("run %s: %v", alg, err)
	}
	var m map[string]string
	if err := json.Unmarshal(buf.Bytes(), &m); err != nil {
		t.Fatalf("json: %v", err)
	}
	return m
}

func TestMLDSA44Pairs(t *testing.T) {
	m := keysFor(t, algMLDSA44)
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

func TestEd25519Pairs(t *testing.T) {
	m := keysFor(t, algEd25519)
	for _, n := range pairNames {
		privName, pubName, _ := strings.Cut(n, ":")
		priv := decode(t, m[privName])
		pub := decode(t, m[pubName])
		if len(priv) != ed25519.PrivateKeySize || len(pub) != ed25519.PublicKeySize {
			t.Fatalf("%s: sizes %d/%d", n, len(priv), len(pub))
		}
		if !bytes.Equal(ed25519.PrivateKey(priv).Public().(ed25519.PublicKey), pub) {
			t.Fatalf("%s: public key does not match private key", n)
		}
	}
}

func TestSharedFieldsAndDefault(t *testing.T) {
	var buf bytes.Buffer
	if err := run(&buf, nil); err != nil {
		t.Fatal(err)
	}
	var m map[string]string
	if err := json.Unmarshal(buf.Bytes(), &m); err != nil {
		t.Fatal(err)
	}
	if len(decode(t, m["appserv_verification"])) != ed25519.PublicKeySize {
		t.Fatal("default alg is not ed25519")
	}
	for _, k := range []string{"dashboard_hmac", "api_master"} {
		if len(decode(t, m[k])) != 32 {
			t.Fatalf("%s: want 32 bytes", k)
		}
	}
	if len(m) != 16 {
		t.Fatalf("field count %d, want 16", len(m))
	}
}

func TestUnknownAlg(t *testing.T) {
	if err := run(&bytes.Buffer{}, []string{"--alg", "rsa"}); err == nil {
		t.Fatal("want error for unknown alg")
	}
}
