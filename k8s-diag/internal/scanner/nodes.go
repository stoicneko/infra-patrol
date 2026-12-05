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
			findings = append(findings, newFinding(node.Name, "node", model.SeverityCrit, "K8S_NODE_NOT_READY", "RB-K8S-NODE",
				fmt.Sprintf("node Ready=%s (%s)", status, reason)))
			nodeIssues++
		}

		for _, pt := range pressureConditions {
			cond, ok := condMap[pt]
			if ok && cond.Status == corev1.ConditionTrue {
				detail := cond.Message
				if detail == "" {
					detail = cond.Reason
				}
				findings = append(findings, newFinding(node.Name, "node", model.SeverityWarn, "K8S_NODE_PRESSURE", "RB-K8S-NODE",
					fmt.Sprintf("node condition %s=True (%s)", pt, detail)))
				nodeIssues++
			}
		}

		if nodeIssues == 0 {
			findings = append(findings, newFinding(node.Name, "node", model.SeverityOK, "K8S_NODE_OK", "",
				"node Ready and no pressure conditions"))
		}
	}

	return findings, nil
}
