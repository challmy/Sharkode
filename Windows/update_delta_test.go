package main

import (
	"bytes"
	"compress/zlib"
	"encoding/binary"
	"testing"
)

func TestRebuildExe(t *testing.T) {
	old := []byte("abcd")
	expected := []byte("bDf!")
	f := updateFile{Size: 4, SHA256: digestHex(expected)}
	build := func(offset, n, l uint32) []byte {
		var b bytes.Buffer
		b.WriteString("SKW1")
		w := zlib.NewWriter(&b)
		binary.Write(w, binary.LittleEndian, [3]uint32{offset, n, l})
		w.Write([]byte{0, 225, 2, '!'})
		w.Close()
		return b.Bytes()
	}
	good := build(1, 3, 1)
	if data, e := rebuildExe(old, good, f); e != nil || !bytes.Equal(data, expected) {
		t.Fatalf("bad output: %x %v", data, e)
	}
	for _, p := range [][]byte{good[:len(good)-1], append(bytes.Clone(good), 0), build(2, 3, 1), build(0, 0, 0), build(0, 0xffffffff, 5), build(0, 0, 4)} {
		if _, e := rebuildExe(old, p, f); e == nil {
			t.Error("accepted invalid delta")
		}
	}
}
