package scanner

import (
	"context"
	"fmt"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"

	"github.com/stoicneko/infra-patrol/k8s-diag/internal/model"
)

var pressureConditions = []corev1.NodeConditionType{
	corev1.NodeMemoryPressure,
	corev1.NodeDiskPressure,
	corev1.NodePIDPressure,
}

// ScanNodes inspects node Ready status and pressure conditions.
func ScanNodes(ctx context.Context, client kubernetes.Interface) ([]model.Finding, error) {
	list, err := client.CoreV1().Nodes().List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, fmt.Errorf("list nodes: %w", err)
	}

	findings := []model.Finding{}
	for _, node := range list.Items {
		condMap := make(map[corev1.NodeConditionType]corev1.NodeCondition, len(node.Status.Conditions))
		for _, c := range node.Status.Conditions {
			condMap[c.Type] = c
		}

		nodeIssues := 0
		readyCond, hasReady := condMap[corev1.NodeReady]
		if !hasReady || readyCond.Status != corev1.ConditionTrue {
			status := string(corev1.ConditionUnknown)
			reason := "missing NodeReady condition"
			if hasReady {
				status = string(readyCond.Status)
				if readyCond.Message != "" {
					reason = readyCond.Message
				} else if readyCond.Reason != "" {
					reason = readyCond.Reason
				}
			}
			findings = append(findings, model.Finding{
				Layer:     "k8s",
				Target:    node.Name,
				Category:  "node",
				Severity:  model.SeverityCrit,
				Code:      "K8S_NODE_NOT_READY",
				Message:   fmt.Sprintf("node Ready=%s (%s)", status, reason),
				RunbookID: "RB-K8S-NODE",
			})
			nodeIssues++
		}

		for _, pt := range pressureConditions {
			cond, ok := condMap[pt]
			if ok && cond.Status == corev1.ConditionTrue {
				detail := cond.Message
				if detail == "" {
					detail = cond.Reason
				}
				findings = append(findings, model.Finding{
					Layer:     "k8s",
					Target:    node.Name,
					Category:  "node",
					Severity:  model.SeverityWarn,
					Code:      "K8S_NODE_PRESSURE",
					Message:   fmt.Sprintf("node condition %s=True (%s)", pt, detail),
					RunbookID: "RB-K8S-NODE",
				})
				nodeIssues++
			}
		}

		if nodeIssues == 0 {
			findings = append(findings, model.Finding{
				Layer:     "k8s",
				Target:    node.Name,
				Category:  "node",
				Severity:  model.SeverityOK,
				Code:      "K8S_NODE_OK",
				Message:   "node Ready and no pressure conditions",
				RunbookID: "",
			})
		}
	}

	return findings, nil
}
