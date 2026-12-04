// keygen emits fresh mountOS hub key material as JSON (base64 std encoding).
// Run ONCE by the operator at bootstrap; seed-vault.sh writes the values into
// Vault. Signing keypairs use the text forms the servers parse:
//
//	mldsa44:  private = "mldsa44:" + base64(32-byte seed), public = base64(1312 bytes)
//	ed25519:  private = base64(64 bytes, seed then public key), public = base64(32 bytes)
//
// A verifier picks the algorithm from the public key size. --alg selects the
// algorithm for every pair. The default stays ed25519 until every client that
// verifies a service key (the native mount clients too) supports ML-DSA-44.
// HMAC and api-master secrets are 32 random bytes. No dependencies.
//
// appserv also has an equivalent `appserv keygen` subcommand (identical output
// shape) for use on an already-provisioned Linux node. This standalone tool
// stays the primary path for the deploy package's seed scripts: clients only
// ever get the published mountos.sh/install appserv binary (linux/{amd64,arm64} only, per
// the production release matrix), not the mountos-servers source needed to
// build appserv for their own workstation. This tiny zero-dependency binary
// is what actually runs cross-platform for them.
package main

import (
	"crypto/ed25519"
	"crypto/mldsa"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"os"
)

const (
	algMLDSA44 = "mldsa44"
	algEd25519 = "ed25519"

	// mldsa44Prefix tags the private key text form of ML-DSA-44.
	mldsa44Prefix = "mldsa44:"
)

func b64(b []byte) string { return base64.StdEncoding.EncodeToString(b) }

func randB64(n int) (string, error) {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return b64(b), nil
}

// genPair returns the private and public text forms of a fresh keypair.
func genPair(alg string) (priv, pub string, err error) {
	switch alg {
	case algMLDSA44:
		sk, err := mldsa.GenerateKey(mldsa.MLDSA44())
		if err != nil {
			return "", "", err
		}
		return mldsa44Prefix + b64(sk.Bytes()), b64(sk.PublicKey().Bytes()), nil
	case algEd25519:
		p, sk, err := ed25519.GenerateKey(rand.Reader)
		if err != nil {
			return "", "", err
		}
		return b64(sk), b64(p), nil
	}
	return "", "", fmt.Errorf("unknown --alg %q (want %s or %s)", alg, algMLDSA44, algEd25519)
}

// generate builds the full key set. Each consumer reads only the fields it
// needs. Hub seed uses appserv/admin/hmac/api_master; region seed uses
// dataserv/gcserv/blockserv (generated unconditionally, whether or not the
// service runs there). dashboard_* and provider2dashboard_* are generated
// unconditionally too, whether or not mountos-admin-client is deployed.
func generate(alg string) (map[string]string, error) {
	out := map[string]string{}
	// Private half first, public half second. The operator keeps admin_private
	// (signs admin SDK JWTs) and provider2dashboard_signing (mints dashboard
	// login tokens).
	pairs := []struct{ priv, pub string }{
		{"appserv_signing", "appserv_verification"},
		{"admin_private", "admin_public"}, // admin_public -> PROVIDER_VERIFICATION_KEY
		{"dataserv_signing", "dataserv_verification"},
		{"gcserv_signing", "gcserv_verification"},
		{"blockserv_signing", "blockserv_verification"},
		{"dashboard_signing", "dashboard_verification"},                   // DASHBOARD_SIGNING_KEY, DASHBOARD_VERIFICATION_KEY
		{"provider2dashboard_signing", "provider2dashboard_verification"}, // pub -> PROVIDER2DASHBOARD_VERIFICATION_KEY
	}
	for _, p := range pairs {
		priv, pub, err := genPair(alg)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", p.priv, err)
		}
		out[p.priv], out[p.pub] = priv, pub
	}
	for _, name := range []string{"dashboard_hmac", "api_master"} {
		v, err := randB64(32)
		if err != nil {
			return nil, fmt.Errorf("%s: %w", name, err)
		}
		out[name] = v
	}
	return out, nil
}

func run(w io.Writer, args []string) error {
	fs := flag.NewFlagSet("keygen", flag.ContinueOnError)
	alg := fs.String("alg", algEd25519, "signing key algorithm: mldsa44 or ed25519")
	if err := fs.Parse(args); err != nil {
		return err
	}
	out, err := generate(*alg)
	if err != nil {
		return err
	}
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	return enc.Encode(out)
}

func main() {
	if err := run(os.Stdout, os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "keygen:", err)
		os.Exit(1)
	}
}
