package main

import (
	"bytes"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"strings"
	"testing"
)

func TestAccountJoin(t *testing.T) {
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	p := profile{Device: uuid(), Key: bytes.Repeat([]byte{5}, 32)}
	id := uuid()
	wrapped, err := p.joinReply(id, x509.MarshalPKCS1PublicKey(&key.PublicKey))
	if err != nil {
		t.Fatal(err)
	}
	plain, err := rsa.DecryptOAEP(sha256.New(), rand.Reader, key, wrapped, nil)
	if err != nil || !bytes.Equal(plain, append([]byte(strings.ToLower(p.Device+"/"+id+"/")), p.Key...)) {
		t.Fatal("mismatch")
	}
	if _, err = p.joinReply(id, make([]byte, 270)); err == nil {
		t.Fatal("bad key accepted")
	}
}
