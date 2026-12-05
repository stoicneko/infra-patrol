package output

import (
	"encoding/json"
	"fmt"
	"io"
	"text/tabwriter"

	"github.com/stoicneko/infra-patrol/k8s-diag/internal/model"
)

// RenderTable writes a human-readable tabular summary of the report.
func RenderTable(w io.Writer, r model.Report) error {
	tw := tabwriter.NewWriter(w, 0, 4, 2, ' ', 0)
	if _, err := fmt.Fprintln(tw, "SEVERITY\tTARGET\tCATEGORY\tCODE\tRUNBOOK\tMESSAGE"); err != nil {
		return err
	}
	for _, f := range r.Findings {
		rb := f.RunbookID
		if rb == "" {
			rb = "-"
		}
		if _, err := fmt.Fprintf(tw, "%s\t%s\t%s\t%s\t%s\t%s\n", f.Severity, f.Target, f.Category, f.Code, rb, f.Message); err != nil {
			return err
		}
	}
	if err := tw.Flush(); err != nil {
		return err
	}
	_, err := fmt.Fprintf(w, "Summary: ok=%d warn=%d crit=%d\n", r.Summary.OK, r.Summary.Warn, r.Summary.Crit)
	return err
}

// RenderJSON encodes the report as indented JSON.
func RenderJSON(w io.Writer, r model.Report) error {
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	return enc.Encode(r)
}
