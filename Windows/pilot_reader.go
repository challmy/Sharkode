package main

import (
	"bufio"
	"context"
	"encoding/base64"
	"fmt"
	"io"
	"os/exec"
	"strings"
)

// Owned exclusively by one Pilot job. Only geometry crosses stdin.
// Never reuse controls, even for successive observations of the same HWND.
type pilotReader struct {
	cmd *exec.Cmd
	in  io.WriteCloser
	out *bufio.Reader
}

func (r *pilotReader) close() {
	if r.cmd == nil {
		return
	}
	r.in.Close()
	r.cmd.Process.Kill()
	r.cmd.Wait()
	*r = pilotReader{}
}

func (r *pilotReader) read(ctx context.Context, sc screenContext, newCmd func() *exec.Cmd) (string, error) {
	if ctx.Err() != nil {
		return "", ctx.Err()
	}
	if r.cmd == nil {
		cmd := newCmd()
		in, err := cmd.StdinPipe()
		if err != nil {
			return "", err
		}
		out, err := cmd.StdoutPipe()
		if err != nil {
			in.Close()
			return "", err
		}
		if err = cmd.Start(); err != nil {
			in.Close()
			out.Close()
			return "", err
		}
		*r = pilotReader{cmd, in, bufio.NewReaderSize(out, 65536)}
	}
	proc := r.cmd.Process
	stop := context.AfterFunc(ctx, func() { proc.Kill() })
	_, err := fmt.Fprintf(r.in, "%d %d %d %d %d\n", sc.window, sc.left, sc.width, sc.top, sc.height)
	var raw []byte
	if err == nil {
		var line []byte
		line, err = r.out.ReadSlice('\n')
		if err == nil {
			val := strings.TrimSpace(string(line))
			if !strings.HasPrefix(val, "OK:") {
				err = fmt.Errorf("invalid control response")
			} else {
				raw, err = base64.StdEncoding.DecodeString(val[3:])
			}
		}
	}
	if !stop() || ctx.Err() != nil {
		err = ctx.Err()
	}
	if err != nil {
		r.close()
		return "", err
	}
	return string(raw), nil
}
