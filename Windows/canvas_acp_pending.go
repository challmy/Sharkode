package main

import (
	"context"
	"slices"
	"time"
)

// Qwen Code allocates the session ID before creating the transcript. There is
// nothing for a new process to load until the first prompt has been submitted.
type pendingSession struct {
	room   acpRoom
	cancel context.CancelFunc
	done   chan struct{}
	first  chan func(*acpReadPipe) error
	result chan error
}

func (s *pendingSession) use(ctx context.Context, run func(*acpReadPipe, bool) error) error {
	select {
	case <-ctx.Done():
		s.cancel()
		return ctx.Err()
	case <-s.done:
		return badACP
	case s.first <- func(p *acpReadPipe) error { return run(p, s.room.load) }:
	}
	stop := context.AfterFunc(ctx, s.cancel)
	defer stop()
	return <-s.result
}

func holdNewSession(ctx context.Context, program acpProgram, create func(*acpReadPipe, bool) error, allowed func() bool) (*pendingSession, error) {
	life, cancel := context.WithCancel(context.Background())
	s := &pendingSession{cancel: cancel, done: make(chan struct{}), first: make(chan func(*acpReadPipe) error), result: make(chan error, 1)}
	startup := time.AfterFunc(acpForegroundLimit, cancel)
	stop := context.AfterFunc(ctx, cancel)
	ready := make(chan error, 1)
	go func() {
		defer close(s.done)
		defer cancel()
		created := false
		err := program.connect(life, func(p *acpReadPipe, load bool) error {
			if err := create(p, load); err != nil {
				return err
			}
			if !startup.Stop() || !stop() || ctx.Err() != nil {
				return context.DeadlineExceeded
			}
			created = true
			ready <- nil
			idle := time.NewTimer(5 * time.Minute)
			defer idle.Stop()
			check := time.NewTicker(time.Second)
			defer check.Stop()
			for {
				select {
				case f := <-s.first:
					return f(p)
				case <-life.Done():
					return life.Err()
				case <-idle.C:
					return context.DeadlineExceeded
				case <-check.C:
					if !allowed() {
						return badACP
					}
				}
			}
		})
		if !created {
			startup.Stop()
			stop()
			ready <- err
		} else {
			s.result <- err
		}
	}()
	if err := <-ready; err != nil {
		return nil, err
	}
	return s, nil
}

func (c *canvasClient) prunePending() {
	for id, s := range c.unsent {
		select {
		case <-s.done:
			delete(c.unsent, id)
		default:
		}
	}
}

func (c *canvasClient) retainPending(b *acpListing, rows []object) []object {
	c.prunePending()
	for id, s := range c.unsent {
		r := s.room
		p, ok := b.scan.acpProviders[r.program.name]
		if !ok {
			// Intermediate pages need not contain the provider yet.
			if !b.partial {
				s.cancel()
				delete(c.unsent, id)
			}
			continue
		}
		if !sharingPreference(canvasACPWrite) || p.path != r.program.path || !slices.Equal(p.args, r.program.args) {
			s.cancel()
			delete(c.unsent, id)
			continue
		}
		if _, ok := b.scan.acpRooms[id]; !ok {
			b.scan.acpRooms[id] = r
			if !b.published[id] {
				rows = append(rows, r.view(true))
			}
		}
	}
	return rows
}
