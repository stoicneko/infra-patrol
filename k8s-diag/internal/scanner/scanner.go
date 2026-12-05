package scanner

import (
	"context"

	"k8s.io/client-go/kubernetes"

	"github.com/stoicneko/infra-patrol/k8s-diag/internal/model"
)

type Options struct {
	Namespace      string
	CheckNodes     bool
	CheckPods      bool
	CheckWorkloads bool
	CheckEvents    bool
}

// Run executes the enabled Kubernetes diagnostics and returns a unified Report.
func Run(ctx context.Context, client kubernetes.Interface, opts Options) (model.Report, error) {
	findings := []model.Finding{}

	if opts.CheckNodes {
		nf, err := ScanNodes(ctx, client)
		if err != nil {
			return model.Report{}, err
		}
		findings = append(findings, nf...)
	}

	if opts.CheckPods {
		pf, err := ScanAbnormalPods(ctx, client, opts.Namespace)
		if err != nil {
			return model.Report{}, err
		}
		findings = append(findings, pf...)
	}

	if opts.CheckWorkloads {
		wf, err := ScanUnboundedWorkloads(ctx, client, opts.Namespace)
		if err != nil {
			return model.Report{}, err
		}
		findings = append(findings, wf...)
	}

	if opts.CheckEvents {
		ef, err := ScanWarningEvents(ctx, client, opts.Namespace)
		if err != nil {
			return model.Report{}, err
		}
		findings = append(findings, ef...)
	}

	return model.NewReport("k8s-diag", findings), nil
}

// newFinding builds a k8s-layer finding; every scanner reports through it.
func newFinding(target, category string, severity model.Severity, code, runbookID, message string) model.Finding {
	return model.Finding{
		Layer:     "k8s",
		Target:    target,
		Category:  category,
		Severity:  severity,
		Code:      code,
		Message:   message,
		RunbookID: runbookID,
	}
}
