package scanner

import (
	"context"
	"fmt"
	"sort"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"

	"github.com/stoicneko/infra-patrol/k8s-diag/internal/model"
)

type eventAggKey struct {
	namespace string
	object    string
	reason    string
}

type eventAggVal struct {
	count   int
	latest  time.Time
	message string
}

// ScanWarningEvents collects and aggregates Kubernetes Warning events by object and reason.
func ScanWarningEvents(ctx context.Context, client kubernetes.Interface, namespace string) ([]model.Finding, error) {
	list, err := client.CoreV1().Events(namespace).List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, fmt.Errorf("list events: %w", err)
	}

	agg := make(map[eventAggKey]*eventAggVal)
	for _, ev := range list.Items {
		if ev.Type != corev1.EventTypeWarning {
			continue
		}

		obj := fmt.Sprintf("%s/%s", ev.InvolvedObject.Kind, ev.InvolvedObject.Name)
		key := eventAggKey{
			namespace: ev.Namespace,
			object:    obj,
			reason:    ev.Reason,
		}

		cnt := int(ev.Count)
		if cnt <= 0 {
			cnt = 1
		}
		ts := eventTimestamp(ev)

		cur, exists := agg[key]
		if !exists {
			agg[key] = &eventAggVal{
				count:   cnt,
				latest:  ts,
				message: ev.Message,
			}
			continue
		}

		cur.count += cnt
		if !ts.Before(cur.latest) {
			cur.latest = ts
			cur.message = ev.Message
		}
	}

	keys := make([]eventAggKey, 0, len(agg))
	for k := range agg {
		keys = append(keys, k)
	}
	sort.Slice(keys, func(i, j int) bool {
		if keys[i].namespace != keys[j].namespace {
			return keys[i].namespace < keys[j].namespace
		}
		if keys[i].object != keys[j].object {
			return keys[i].object < keys[j].object
		}
		return keys[i].reason < keys[j].reason
	})

	findings := make([]model.Finding, 0, len(keys))
	for _, k := range keys {
		v := agg[k]
		findings = append(findings, model.Finding{
			Layer:     "k8s",
			Target:    fmt.Sprintf("%s/%s", k.namespace, k.object),
			Category:  "event",
			Severity:  model.SeverityWarn,
			Code:      "K8S_WARNING_EVENT",
			Message:   fmt.Sprintf("%s (x%d): %s", k.reason, v.count, v.message),
			RunbookID: "RB-K8S-EVENTS",
		})
	}

	return findings, nil
}

func eventTimestamp(ev corev1.Event) time.Time {
	if !ev.EventTime.IsZero() {
		return ev.EventTime.Time
	}
	return ev.LastTimestamp.Time
}
