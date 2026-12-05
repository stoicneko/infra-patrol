package scanner

import (
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/kubernetes/fake"
)

// NewMockClientset returns a fake Kubernetes clientset preloaded with representative fault fixtures.
func NewMockClientset() kubernetes.Interface {
	now := time.Date(2026, 12, 5, 17, 0, 0, 0, time.UTC)

	nodeReady := &corev1.Node{
		ObjectMeta: metav1.ObjectMeta{Name: "node-01"},
		Status: corev1.NodeStatus{
			Conditions: []corev1.NodeCondition{
				{Type: corev1.NodeReady, Status: corev1.ConditionTrue, Reason: "KubeletReady"},
			},
		},
	}

	nodePressure := &corev1.Node{
		ObjectMeta: metav1.ObjectMeta{Name: "node-02"},
		Status: corev1.NodeStatus{
			Conditions: []corev1.NodeCondition{
				{Type: corev1.NodeReady, Status: corev1.ConditionTrue, Reason: "KubeletReady"},
				{
					Type:    corev1.NodeMemoryPressure,
					Status:  corev1.ConditionTrue,
					Reason:  "KubeletHasInsufficientMemory",
					Message: "kubelet has insufficient memory available",
				},
			},
		},
	}

	pendingPod := &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: "api-pending", Namespace: "default"},
		Status: corev1.PodStatus{
			Phase: corev1.PodPending,
			Conditions: []corev1.PodCondition{
				{
					Type:    corev1.PodScheduled,
					Status:  corev1.ConditionFalse,
					Reason:  "Unschedulable",
					Message: "0/2 nodes are available: 2 Insufficient memory",
				},
			},
		},
	}

	crashPod := &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: "worker-crash", Namespace: "default"},
		Status: corev1.PodStatus{
			Phase: corev1.PodRunning,
			ContainerStatuses: []corev1.ContainerStatus{
				{
					Name:         "worker",
					RestartCount: 6,
					State: corev1.ContainerState{
						Waiting: &corev1.ContainerStateWaiting{
							Reason:  "CrashLoopBackOff",
							Message: "back-off 5m0s restarting failed container=worker",
						},
					},
				},
			},
		},
	}

	oomPod := &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: "cache-oom", Namespace: "patrol-demo"},
		Status: corev1.PodStatus{
			Phase: corev1.PodRunning,
			ContainerStatuses: []corev1.ContainerStatus{
				{
					Name:         "redis",
					RestartCount: 3,
					LastTerminationState: corev1.ContainerState{
						Terminated: &corev1.ContainerStateTerminated{
							Reason:   "OOMKilled",
							ExitCode: 137,
						},
					},
				},
			},
		},
	}

	depNoLimits := &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{Name: "web-api", Namespace: "default"},
		Spec: appsv1.DeploymentSpec{
			Template: corev1.PodTemplateSpec{
				Spec: corev1.PodSpec{
					Containers: []corev1.Container{
						{
							Name:  "api",
							Image: "nginx:1.27",
							Resources: corev1.ResourceRequirements{
								Requests: corev1.ResourceList{
									corev1.ResourceCPU:    resource.MustParse("100m"),
									corev1.ResourceMemory: resource.MustParse("128Mi"),
								},
							},
						},
					},
				},
			},
		},
	}

	stsNoRequests := &appsv1.StatefulSet{
		ObjectMeta: metav1.ObjectMeta{Name: "redis-cluster", Namespace: "patrol-demo"},
		Spec: appsv1.StatefulSetSpec{
			Template: corev1.PodTemplateSpec{
				Spec: corev1.PodSpec{
					Containers: []corev1.Container{
						{
							Name:  "redis",
							Image: "redis:7.2",
							Resources: corev1.ResourceRequirements{
								Limits: corev1.ResourceList{
									corev1.ResourceCPU:    resource.MustParse("500m"),
									corev1.ResourceMemory: resource.MustParse("512Mi"),
								},
							},
						},
					},
				},
			},
		},
	}

	kubeSysDS := &appsv1.DaemonSet{
		ObjectMeta: metav1.ObjectMeta{Name: "kube-proxy-mock", Namespace: "kube-system"},
		Spec: appsv1.DaemonSetSpec{
			Template: corev1.PodTemplateSpec{
				Spec: corev1.PodSpec{
					Containers: []corev1.Container{
						{Name: "kube-proxy", Image: "registry.k8s.io/kube-proxy:v1.31.2"},
					},
				},
			},
		},
	}

	evPending := &corev1.Event{
		ObjectMeta: metav1.ObjectMeta{Name: "ev-pending", Namespace: "default"},
		Type:       corev1.EventTypeWarning,
		Reason:     "FailedScheduling",
		Message:    "0/2 nodes are available: 2 Insufficient memory",
		Count:      3,
		InvolvedObject: corev1.ObjectReference{
			Kind:      "Pod",
			Namespace: "default",
			Name:      "api-pending",
		},
		LastTimestamp: metav1.NewTime(now),
	}

	evCrash := &corev1.Event{
		ObjectMeta: metav1.ObjectMeta{Name: "ev-crash", Namespace: "default"},
		Type:       corev1.EventTypeWarning,
		Reason:     "BackOff",
		Message:    "Back-off restarting failed container worker in pod worker-crash_default",
		Count:      5,
		InvolvedObject: corev1.ObjectReference{
			Kind:      "Pod",
			Namespace: "default",
			Name:      "worker-crash",
		},
		LastTimestamp: metav1.NewTime(now.Add(1 * time.Minute)),
	}

	evOOM := &corev1.Event{
		ObjectMeta: metav1.ObjectMeta{Name: "ev-oom", Namespace: "patrol-demo"},
		Type:       corev1.EventTypeWarning,
		Reason:     "OOMKilling",
		Message:    "Memory cgroup out of memory: Killed process 1234 (redis-server)",
		Count:      2,
		InvolvedObject: corev1.ObjectReference{
			Kind:      "Pod",
			Namespace: "patrol-demo",
			Name:      "cache-oom",
		},
		LastTimestamp: metav1.NewTime(now.Add(2 * time.Minute)),
	}

	evNormal := &corev1.Event{
		ObjectMeta: metav1.ObjectMeta{Name: "ev-normal", Namespace: "default"},
		Type:       corev1.EventTypeNormal,
		Reason:     "Pulled",
		Message:    "Successfully pulled image",
		Count:      1,
		InvolvedObject: corev1.ObjectReference{
			Kind:      "Pod",
			Namespace: "default",
			Name:      "web-api-0",
		},
		LastTimestamp: metav1.NewTime(now),
	}

	return fake.NewSimpleClientset(
		nodeReady,
		nodePressure,
		pendingPod,
		crashPod,
		oomPod,
		depNoLimits,
		stsNoRequests,
		kubeSysDS,
		evPending,
		evCrash,
		evOOM,
		evNormal,
	)
}
