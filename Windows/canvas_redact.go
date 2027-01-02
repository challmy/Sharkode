package main

import "regexp"

var (
	canvasRedactAuth   = regexp.MustCompile(`(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}`)
	canvasRedactKeys   = regexp.MustCompile(`\b(sk-[A-Za-z0-9_-]{12,}|gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{20,}|glpat-[A-Za-z0-9_-]{16,})\b`)
	canvasRedactAssign = regexp.MustCompile(`(?i)\b(password|passwd|pwd|secret|token|api[_-]?key|access[_-]?key|auth[_-]?token|private[_-]?key|client[_-]?secret)(\s*[:=]\s*)["']?[^\s"',;]{6,}["']?`)
	canvasRedactURL    = regexp.MustCompile(`(?i)([a-z][a-z0-9+.-]*://)[^/\s:@]+:[^/\s@]+@`)
	canvasRedactLong   = regexp.MustCompile(`\b[A-Za-z0-9+/]{40,}={0,2}\b`)
)

// canvasRedact strips credential-shaped substrings from text shown on the phone.
func canvasRedact(s string) string {
	if s == "" {
		return s
	}
	s = canvasRedactAuth.ReplaceAllString(s, "$1 [REDACTED]")
	s = canvasRedactKeys.ReplaceAllString(s, "[REDACTED]")
	s = canvasRedactAssign.ReplaceAllString(s, "$1$2[REDACTED]")
	s = canvasRedactURL.ReplaceAllString(s, "${1}[REDACTED]@")
	s = canvasRedactLong.ReplaceAllString(s, "[REDACTED]")
	return s
}
