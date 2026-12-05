package scanner

import (
	"context"
	"fmt"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"

	"github.com/stoicneko/infra-patrol/k8s-diag/internal/model"
)

const highRestartThreshold int32 = 5

// notReadyGrace leaves room for slow-starting apps before a Running but not-ready container is reported.
const notReadyGrace = 5 * time.Minute

// ScanAbnormalPods detects Pending, CrashLoopBackOff, ImagePullBackOff, OOMKilled, Failed, and high-restart pods.
func ScanAbnormalPods(ctx context.Context, client kubernetes.Interface, namespace string) ([]model.Finding, error) {
	list, err := client.CoreV1().Pods(namespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, fmt.Errorf("list pods: %w", err)
	}

	findings := []model.Finding{}
	for _, pod := range list.Items {
		target := fmt.Sprintf("%s/%s", pod.Namespace, pod.Name)
		podAbnormal := false

		if pod.Status.Phase == corev1.PodPending {
			detail := pendingReason(pod)
			findings = append(findings, model.Finding{
				Layer:     "k8s",
				Target:    target,
				Category:  "pod",
				Severity:  model.SeverityWarn,
				Code:      "K8S_POD_PENDING",
				Message:   detail,
				RunbookID: "RB-K8S-POD-PENDING",
			})
			podAbnormal = true
		}

		allStatuses := make([]corev1.ContainerStatus, 0, len(pod.Status.InitContainerStatuses)+len(pod.Status.ContainerStatuses))
		allStatuses = append(allStatuses, pod.Status.InitContainerStatuses...)
		allStatuses = append(allStatuses, pod.Status.ContainerStatuses...)

		for _, cs := range allStatuses {
			cf := inspectContainerStatus(target, cs)
			if len(cf) > 0 {
				findings = append(findings, cf...)
				podAbnormal = true
			}
		}

		for _, cs := range pod.Status.ContainerStatuses {
			if f, ok := notReadyFinding(target, cs); ok {
				findings = append(findings, f)
				podAbnormal = true
			}
		}

		if pod.Status.Phase == corev1.PodFailed && !podAbnormal {
			msg := pod.Status.Message
			if msg == "" {
				msg = fmt.Sprintf("pod in Failed phase (reason=%s)", pod.Status.Reason)
			}
			findings = append(findings, model.Finding{
				Layer:     "k8s",
				Target:    target,
				Category:  "pod",
				Severity:  model.SeverityCrit,
				Code:      "K8S_POD_FAILED",
				Message:   msg,
				RunbookID: "RB-K8S-POD-CRASHLOOP",
			})
		}
	}

	return findings, nil
}

func pendingReason(pod corev1.Pod) string {
	for _, cond := range pod.Status.Conditions {
		if cond.Type == corev1.PodScheduled && cond.Status == corev1.ConditionFalse {
			if cond.Message != "" {
				return fmt.Sprintf("pod Pending (%s: %s)", cond.Reason, cond.Message)
			}
			if cond.Reason != "" {
				return fmt.Sprintf("pod Pending (%s)", cond.Reason)
			}
		}
	}
	if pod.Status.Message != "" {
		return fmt.Sprintf("pod Pending (%s)", pod.Status.Message)
	}
	return "pod Pending"
}

func inspectContainerStatus(target string, cs corev1.ContainerStatus) []model.Finding {
	findings := []model.Finding{}
	flaggedRestartCause := false

	if cs.State.Waiting != nil {
		reason := cs.State.Waiting.Reason
		switch reason {
		case "CrashLoopBackOff":
			findings = append(findings, model.Finding{
				Layer:     "k8s",
				Target:    target,
				Category:  "pod",
				Severity:  model.SeverityCrit,
				Code:      "K8S_POD_CRASHLOOP",
				Message:   fmt.Sprintf("container %s in CrashLoopBackOff (restarts=%d): %s", cs.Name, cs.RestartCount, cs.State.Waiting.Message),
				RunbookID: "RB-K8S-POD-CRASHLOOP",
			})
			flaggedRestartCause = true
		case "ImagePullBackOff", "ErrImagePull", "CreateContainerConfigError":
			findings = append(findings, model.Finding{
				Layer:     "k8s",
				Target:    target,
				Category:  "pod",
				Severity:  model.SeverityCrit,
				Code:      "K8S_POD_IMAGEPULL",
				Message:   fmt.Sprintf("container %s waiting (%s): %s", cs.Name, reason, cs.State.Waiting.Message),
				RunbookID: "RB-K8S-POD-CRASHLOOP",
			})
			flaggedRestartCause = true
		}
	}

	if isOOMKilled(cs.State.Terminated) || isOOMKilled(cs.LastTerminationState.Terminated) {
		findings = append(findings, model.Finding{
			Layer:     "k8s",
			Target:    target,
			Category:  "pod",
			Severity:  model.SeverityCrit,
			Code:      "K8S_POD_OOMKILLED",
			Message:   fmt.Sprintf("container %s terminated with OOMKilled (restarts=%d)", cs.Name, cs.RestartCount),
			RunbookID: "RB-K8S-POD-OOM",
		})
		flaggedRestartCause = true
	} else if cs.State.Terminated != nil && cs.State.Terminated.ExitCode != 0 {
		code := "K8S_POD_FAILED"
		if cs.RestartCount > 0 {
			code = "K8S_POD_CRASHLOOP"
		}
		findings = append(findings, model.Finding{
			Layer:     "k8s",
			Target:    target,
			Category:  "pod",
			Severity:  model.SeverityCrit,
			Code:      code,
			Message:   fmt.Sprintf("container %s terminated with %s (exit=%d, restarts=%d)", cs.Name, cs.State.Terminated.Reason, cs.State.Terminated.ExitCode, cs.RestartCount),
			RunbookID: "RB-K8S-POD-CRASHLOOP",
		})
		flaggedRestartCause = true
	}

	if !flaggedRestartCause && cs.RestartCount >= highRestartThreshold {
		findings = append(findings, model.Finding{
			Layer:     "k8s",
			Target:    target,
			Category:  "pod",
			Severity:  model.SeverityWarn,
			Code:      "K8S_POD_HIGH_RESTARTS",
			Message:   fmt.Sprintf("container %s restart count %d >= %d", cs.Name, cs.RestartCount, highRestartThreshold),
			RunbookID: "RB-K8S-POD-CRASHLOOP",
		})
	}

	return findings
}

// notReadyFinding flags a container that has been Running past the grace period without
// passing its readiness probe, so it silently receives no Service traffic.
func notReadyFinding(target string, cs corev1.ContainerStatus) (model.Finding, bool) {
	running := cs.State.Running
	if cs.Ready || running == nil || time.Since(running.StartedAt.Time) < notReadyGrace {
		return model.Finding{}, false
	}
	return model.Finding{
		Layer:     "k8s",
		Target:    target,
		Category:  "pod",
		Severity:  model.SeverityWarn,
		Code:      "K8S_POD_NOT_READY",
		Message:   fmt.Sprintf("container %s Running for %s but not Ready (readiness probe failing?)", cs.Name, time.Since(running.StartedAt.Time).Round(time.Minute)),
		RunbookID: "RB-K8S-POD-NOTREADY",
	}, true
}

func isOOMKilled(term *corev1.ContainerStateTerminated) bool {
	return term != nil && term.Reason == "OOMKilled"
}
