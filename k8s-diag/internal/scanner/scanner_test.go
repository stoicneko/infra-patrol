package scanner

import (
	"bytes"
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"

	"github.com/stoicneko/infra-patrol/k8s-diag/internal/model"
	"github.com/stoicneko/infra-patrol/k8s-diag/internal/output"
)

func TestScanNodes(t *testing.T) {
	ctx := context.Background()
	client := NewMockClientset()

	findings, err := ScanNodes(ctx, client)
	if err != nil {
		t.Fatalf("ScanNodes failed: %v", err)
	}

	if !hasFinding(findings, "node-01", model.SeverityOK, "K8S_NODE_OK") {
		t.Fatalf("expected OK finding for node-01, got %+v", findings)
	}
	if !hasFinding(findings, "node-02", model.SeverityWarn, "K8S_NODE_PRESSURE") {
		t.Fatalf("expected K8S_NODE_PRESSURE for node-02, got %+v", findings)
	}

	notReadyClient := fake.NewSimpleClientset(&corev1.Node{
		ObjectMeta: metav1.ObjectMeta{Name: "node-down"},
		Status: corev1.NodeStatus{
			Conditions: []corev1.NodeCondition{
				{Type: corev1.NodeReady, Status: corev1.ConditionFalse, Reason: "KubeletNotReady"},
			},
		},
	})
	nrFindings, err := ScanNodes(ctx, notReadyClient)
	if err != nil {
		t.Fatalf("ScanNodes not-ready failed: %v", err)
	}
	if !hasFinding(nrFindings, "node-down", model.SeverityCrit, "K8S_NODE_NOT_READY") {
		t.Fatalf("expected K8S_NODE_NOT_READY for node-down, got %+v", nrFindings)
	}
}

func TestScanAbnormalPods(t *testing.T) {
	ctx := context.Background()
	client := NewMockClientset()

	findings, err := ScanAbnormalPods(ctx, client, "")
	if err != nil {
		t.Fatalf("ScanAbnormalPods failed: %v", err)
	}

	if !hasFinding(findings, "default/api-pending", model.SeverityWarn, "K8S_POD_PENDING") {
		t.Fatalf("expected K8S_POD_PENDING, got %+v", findings)
	}
	if !hasFinding(findings, "default/worker-crash", model.SeverityCrit, "K8S_POD_CRASHLOOP") {
		t.Fatalf("expected K8S_POD_CRASHLOOP, got %+v", findings)
	}
	if !hasFinding(findings, "patrol-demo/cache-oom", model.SeverityCrit, "K8S_POD_OOMKILLED") {
		t.Fatalf("expected K8S_POD_OOMKILLED, got %+v", findings)
	}

	nsFindings, err := ScanAbnormalPods(ctx, client, "patrol-demo")
	if err != nil {
		t.Fatalf("ScanAbnormalPods namespace filter failed: %v", err)
	}
	if len(nsFindings) != 1 || nsFindings[0].Target != "patrol-demo/cache-oom" {
		t.Fatalf("expected only patrol-demo/cache-oom, got %+v", nsFindings)
	}

	edgeClient := fake.NewSimpleClientset(
		&corev1.Pod{
			ObjectMeta: metav1.ObjectMeta{Name: "img-err", Namespace: "default"},
			Status: corev1.PodStatus{
				Phase: corev1.PodPending,
				ContainerStatuses: []corev1.ContainerStatus{
					{
						Name:  "app",
						State: corev1.ContainerState{Waiting: &corev1.ContainerStateWaiting{Reason: "ImagePullBackOff"}},
					},
				},
			},
		},
		&corev1.Pod{
			ObjectMeta: metav1.ObjectMeta{Name: "flaky", Namespace: "default"},
			Status: corev1.PodStatus{
				Phase: corev1.PodRunning,
				ContainerStatuses: []corev1.ContainerStatus{
					{Name: "app", RestartCount: 7},
				},
			},
		},
	)
	edgeFindings, err := ScanAbnormalPods(ctx, edgeClient, "default")
	if err != nil {
		t.Fatalf("ScanAbnormalPods edge cases failed: %v", err)
	}
	if !hasFinding(edgeFindings, "default/img-err", model.SeverityCrit, "K8S_POD_IMAGEPULL") {
		t.Fatalf("expected K8S_POD_IMAGEPULL, got %+v", edgeFindings)
	}
	if !hasFinding(edgeFindings, "default/flaky", model.SeverityWarn, "K8S_POD_HIGH_RESTARTS") {
		t.Fatalf("expected K8S_POD_HIGH_RESTARTS, got %+v", edgeFindings)
	}
}

func TestScanUnboundedWorkloads(t *testing.T) {
	ctx := context.Background()
	client := NewMockClientset()

	findings, err := ScanUnboundedWorkloads(ctx, client, "")
	if err != nil {
		t.Fatalf("ScanUnboundedWorkloads failed: %v", err)
	}

	if !hasFinding(findings, "default/Deployment/web-api", model.SeverityWarn, "K8S_WORKLOAD_NO_RESOURCES") {
		t.Fatalf("expected Deployment web-api finding, got %+v", findings)
	}
	if !hasFinding(findings, "patrol-demo/StatefulSet/redis-cluster", model.SeverityWarn, "K8S_WORKLOAD_NO_RESOURCES") {
		t.Fatalf("expected StatefulSet redis-cluster finding, got %+v", findings)
	}
	for _, f := range findings {
		if strings.HasPrefix(f.Target, "kube-system/") {
			t.Fatalf("kube-system should be skipped when namespace is empty, got %+v", f)
		}
	}

	nsFindings, err := ScanUnboundedWorkloads(ctx, client, "patrol-demo")
	if err != nil {
		t.Fatalf("ScanUnboundedWorkloads namespace filter failed: %v", err)
	}
	if len(nsFindings) != 1 || nsFindings[0].Target != "patrol-demo/StatefulSet/redis-cluster" {
		t.Fatalf("expected only patrol-demo/StatefulSet/redis-cluster, got %+v", nsFindings)
	}
}

func TestScanWarningEvents(t *testing.T) {
	ctx := context.Background()
	now := time.Date(2026, 12, 5, 17, 0, 0, 0, time.UTC)

	client := fake.NewSimpleClientset(
		&corev1.Event{
			ObjectMeta:     metav1.ObjectMeta{Name: "e1", Namespace: "default"},
			Type:           corev1.EventTypeWarning,
			Reason:         "BackOff",
			Message:        "older message",
			Count:          2,
			InvolvedObject: corev1.ObjectReference{Kind: "Pod", Namespace: "default", Name: "p1"},
			LastTimestamp:  metav1.NewTime(now),
		},
		&corev1.Event{
			ObjectMeta:     metav1.ObjectMeta{Name: "e2", Namespace: "default"},
			Type:           corev1.EventTypeWarning,
			Reason:         "BackOff",
			Message:        "latest message",
			Count:          3,
			InvolvedObject: corev1.ObjectReference{Kind: "Pod", Namespace: "default", Name: "p1"},
			LastTimestamp:  metav1.NewTime(now.Add(2 * time.Minute)),
		},
		&corev1.Event{
			ObjectMeta:     metav1.ObjectMeta{Name: "e3", Namespace: "default"},
			Type:           corev1.EventTypeNormal,
			Reason:         "Started",
			Message:        "Started container",
			Count:          1,
			InvolvedObject: corev1.ObjectReference{Kind: "Pod", Namespace: "default", Name: "p1"},
			LastTimestamp:  metav1.NewTime(now),
		},
	)

	findings, err := ScanWarningEvents(ctx, client, "default")
	if err != nil {
		t.Fatalf("ScanWarningEvents failed: %v", err)
	}
	if len(findings) != 1 {
		t.Fatalf("expected 1 aggregated event finding, got %d (%+v)", len(findings), findings)
	}
	if findings[0].Code != "K8S_WARNING_EVENT" || !strings.Contains(findings[0].Message, "(x5)") || !strings.Contains(findings[0].Message, "latest message") {
		t.Fatalf("unexpected aggregated event finding: %+v", findings[0])
	}
}

func TestRunAndRender(t *testing.T) {
	ctx := context.Background()
	client := NewMockClientset()

	report, err := Run(ctx, client, Options{
		CheckNodes:     true,
		CheckPods:      true,
		CheckWorkloads: true,
		CheckEvents:    true,
	})
	if err != nil {
		t.Fatalf("Run failed: %v", err)
	}

	if report.Source != "k8s-diag" {
		t.Fatalf("expected source k8s-diag, got %s", report.Source)
	}
	if report.Summary.OK+report.Summary.Warn+report.Summary.Crit != len(report.Findings) {
		t.Fatalf("summary counts %+v do not match findings len %d", report.Summary, len(report.Findings))
	}
	if report.Summary.Crit == 0 || report.Summary.Warn == 0 || report.Summary.OK == 0 {
		t.Fatalf("expected non-zero ok/warn/crit counts in mock run, got %+v", report.Summary)
	}

	var tableBuf bytes.Buffer
	if err := output.RenderTable(&tableBuf, report); err != nil {
		t.Fatalf("RenderTable failed: %v", err)
	}
	tableOut := tableBuf.String()
	if !strings.Contains(tableOut, "SEVERITY") || !strings.Contains(tableOut, "K8S_POD_CRASHLOOP") || !strings.Contains(tableOut, "Summary:") {
		t.Fatalf("unexpected table output:\n%s", tableOut)
	}

	var jsonBuf bytes.Buffer
	if err := output.RenderJSON(&jsonBuf, report); err != nil {
		t.Fatalf("RenderJSON failed: %v", err)
	}
	var decoded model.Report
	if err := json.Unmarshal(jsonBuf.Bytes(), &decoded); err != nil {
		t.Fatalf("RenderJSON produced invalid JSON: %v", err)
	}
	if len(decoded.Findings) != len(report.Findings) {
		t.Fatalf("JSON round-trip findings mismatch: got %d want %d", len(decoded.Findings), len(report.Findings))
	}
}

func hasFinding(findings []model.Finding, target string, sev model.Severity, code string) bool {
	for _, f := range findings {
		if f.Target == target && f.Severity == sev && f.Code == code {
			return true
		}
	}
	return false
}

// Kubernetes defaults an omitted request to the container's limit, so a container
// with only limits set is fully bounded and must not be reported as missing requests.
func TestCheckContainerResourcesLimitsImplyRequests(t *testing.T) {
	limitsOnly := corev1.Container{
		Name: "app",
		Resources: corev1.ResourceRequirements{
			Limits: corev1.ResourceList{
				corev1.ResourceCPU:    resource.MustParse("500m"),
				corev1.ResourceMemory: resource.MustParse("256Mi"),
			},
		},
	}
	if f := checkContainerResources("Deployment", "default", "limited", []corev1.Container{limitsOnly}); len(f) != 0 {
		t.Fatalf("limits-only container should not be flagged, got %+v", f)
	}

	requestsOnly := corev1.Container{
		Name: "app",
		Resources: corev1.ResourceRequirements{
			Requests: corev1.ResourceList{
				corev1.ResourceCPU:    resource.MustParse("100m"),
				corev1.ResourceMemory: resource.MustParse("64Mi"),
			},
		},
	}
	f := checkContainerResources("Deployment", "default", "unlimited", []corev1.Container{requestsOnly})
	if len(f) != 1 || !strings.Contains(f[0].Message, "limits.cpu, limits.memory") || strings.Contains(f[0].Message, "requests.") {
		t.Fatalf("requests-only container should be flagged for limits only, got %+v", f)
	}
}

// A container that stays Running but never passes its readiness probe receives no
// traffic; it should be reported once it is past a startup grace period.
func TestScanAbnormalPodsFlagsLongNotReadyContainers(t *testing.T) {
	notReadyPod := func(name string, startedAgo time.Duration) *corev1.Pod {
		return &corev1.Pod{
			ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "default"},
			Status: corev1.PodStatus{
				Phase: corev1.PodRunning,
				ContainerStatuses: []corev1.ContainerStatus{{
					Name:  "app",
					Ready: false,
					State: corev1.ContainerState{Running: &corev1.ContainerStateRunning{
						StartedAt: metav1.NewTime(time.Now().Add(-startedAgo)),
					}},
				}},
			},
		}
	}
	client := fake.NewSimpleClientset(
		notReadyPod("stuck", 30*time.Minute),
		notReadyPod("warming-up", 30*time.Second),
	)

	findings, err := ScanAbnormalPods(context.Background(), client, "")
	if err != nil {
		t.Fatal(err)
	}
	if !hasFinding(findings, "default/stuck", model.SeverityWarn, "K8S_POD_NOT_READY") {
		t.Fatalf("expected K8S_POD_NOT_READY for default/stuck, got %+v", findings)
	}
	for _, f := range findings {
		if f.Target == "default/warming-up" {
			t.Fatalf("container within startup grace period should not be flagged, got %+v", f)
		}
	}
}
