package scanner

import (
	"context"
	"fmt"
	"strings"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"

	"github.com/stoicneko/infra-patrol/k8s-diag/internal/model"
)

// ScanUnboundedWorkloads inspects Deployments, StatefulSets, and DaemonSets for containers missing CPU/Memory requests or limits.
func ScanUnboundedWorkloads(ctx context.Context, client kubernetes.Interface, namespace string) ([]model.Finding, error) {
	findings := []model.Finding{}

	deps, err := client.AppsV1().Deployments(namespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, fmt.Errorf("list deployments: %w", err)
	}
	for _, d := range deps.Items {
		if shouldSkipWorkloadNamespace(namespace, d.Namespace) {
			continue
		}
		findings = append(findings, checkContainerResources("Deployment", d.Namespace, d.Name, d.Spec.Template.Spec.Containers)...)
	}

	sts, err := client.AppsV1().StatefulSets(namespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, fmt.Errorf("list statefulsets: %w", err)
	}
	for _, s := range sts.Items {
		if shouldSkipWorkloadNamespace(namespace, s.Namespace) {
			continue
		}
		findings = append(findings, checkContainerResources("StatefulSet", s.Namespace, s.Name, s.Spec.Template.Spec.Containers)...)
	}

	ds, err := client.AppsV1().DaemonSets(namespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, fmt.Errorf("list daemonsets: %w", err)
	}
	for _, d := range ds.Items {
		if shouldSkipWorkloadNamespace(namespace, d.Namespace) {
			continue
		}
		findings = append(findings, checkContainerResources("DaemonSet", d.Namespace, d.Name, d.Spec.Template.Spec.Containers)...)
	}

	return findings, nil
}

func shouldSkipWorkloadNamespace(requestedNS, objNS string) bool {
	return requestedNS == "" && objNS == "kube-system"
}

func checkContainerResources(kind, ns, name string, containers []corev1.Container) []model.Finding {
	findings := []model.Finding{}
	target := fmt.Sprintf("%s/%s/%s", ns, kind, name)

	for _, c := range containers {
		_, hasCPULimit := c.Resources.Limits[corev1.ResourceCPU]
		_, hasMemLimit := c.Resources.Limits[corev1.ResourceMemory]
		missing := []string{}
		// An omitted request defaults to the limit, so it only counts as missing when the limit is missing too.
		if _, ok := c.Resources.Requests[corev1.ResourceCPU]; !ok && !hasCPULimit {
			missing = append(missing, "requests.cpu")
		}
		if _, ok := c.Resources.Requests[corev1.ResourceMemory]; !ok && !hasMemLimit {
			missing = append(missing, "requests.memory")
		}
		if !hasCPULimit {
			missing = append(missing, "limits.cpu")
		}
		if !hasMemLimit {
			missing = append(missing, "limits.memory")
		}

		if len(missing) > 0 {
			findings = append(findings, model.Finding{
				Layer:     "k8s",
				Target:    target,
				Category:  "workload_resources",
				Severity:  model.SeverityWarn,
				Code:      "K8S_WORKLOAD_NO_RESOURCES",
				Message:   fmt.Sprintf("container %s missing %s", c.Name, strings.Join(missing, ", ")),
				RunbookID: "RB-K8S-RESOURCES",
			})
		}
	}

	return findings
}
