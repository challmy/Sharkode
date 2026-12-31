package main

import (
	"context"
	"errors"
)

type pilotPaths [][][]int

func (paths pilotPaths) valid() bool {
	if len(paths) < 1 || len(paths) > 64 {
		return false
	}
	count := 0
	for _, line := range paths {
		if len(line) < 2 {
			return false
		}
		count += len(line)
		if count > 1200 {
			return false
		}
		for _, p := range line {
			if len(p) != 2 || p[0] < 0 || p[0] > 1000 || p[1] < 0 || p[1] > 1000 {
				return false
			}
		}
	}
	return true
}

type pilotMarks struct {
	refs        []pilotReference
	lastOpened  string
	ctx         context.Context
	stop        context.CancelFunc
	layers      []pilotPaths
	captions    bool
	style       pilotSubtitleStyle
	captionStop context.CancelFunc
	render      func(context.Context, screenContext, []pilotPaths) error
}

func (m *pilotMarks) apply(sc screenContext, a pilotAction) error {
	bad := errors.New("请指定有效的标注编号或路径。")
	next := append([]pilotPaths(nil), m.layers...)
	switch a.Tool {
	case "draw":
		if !a.Paths.valid() || len(next) >= 12 {
			return bad
		}
		next = append(next, a.Paths)
	case "clear":
		next = nil
	case "erase":
		i := a.Steps - 1
		if i < 0 || i >= len(next) {
			return bad
		}
		next = append(next[:i], next[i+1:]...)
	default:
		return bad
	}
	if m.ctx.Err() != nil {
		return m.ctx.Err()
	}
	ctx, cancel := context.WithCancel(m.ctx)
	if len(next) > 0 {
		render := m.render
		if render == nil {
			render = pilotOverlay
		}
		if e := render(ctx, sc, next); e != nil {
			cancel()
			return e
		}
	}
	if m.stop != nil {
		m.stop()
	}
	m.stop = cancel
	m.layers = next
	return nil
}

func (m *pilotMarks) hideCaption() {
	if m.captionStop != nil {
		m.captionStop()
		m.captionStop = nil
	}
	m.captions = false
}
