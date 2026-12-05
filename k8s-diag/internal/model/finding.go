package model

import "time"

type Severity string

const (
	SeverityOK   Severity = "OK"
	SeverityWarn Severity = "WARN"
	SeverityCrit Severity = "CRIT"
)

type Finding struct {
	Layer     string   `json:"layer"`
	Target    string   `json:"target"`
	Category  string   `json:"category"`
	Severity  Severity `json:"severity"`
	Code      string   `json:"code"`
	Message   string   `json:"message"`
	RunbookID string   `json:"runbook_id"`
}

type Summary struct {
	OK   int `json:"ok"`
	Warn int `json:"warn"`
	Crit int `json:"crit"`
}

type Report struct {
	Source      string    `json:"source"`
	GeneratedAt string    `json:"generated_at"`
	Summary     Summary   `json:"summary"`
	Findings    []Finding `json:"findings"`
}

// NewReport builds a Report with initialized findings slice and computed severity counts.
func NewReport(source string, findings []Finding) Report {
	normalized := make([]Finding, len(findings))
	copy(normalized, findings)

	var summary Summary
	for _, f := range normalized {
		switch f.Severity {
		case SeverityOK:
			summary.OK++
		case SeverityWarn:
			summary.Warn++
		case SeverityCrit:
			summary.Crit++
		}
	}

	return Report{
		Source:      source,
		GeneratedAt: time.Now().UTC().Format(time.RFC3339),
		Summary:     summary,
		Findings:    normalized,
	}
}
