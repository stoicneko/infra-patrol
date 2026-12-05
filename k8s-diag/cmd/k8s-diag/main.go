package main

import (
	"context"
	"fmt"
	"os"
	"time"

	"github.com/spf13/cobra"
	"k8s.io/client-go/kubernetes"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"

	"github.com/stoicneko/infra-patrol/k8s-diag/internal/output"
	"github.com/stoicneko/infra-patrol/k8s-diag/internal/scanner"
)

const apiTimeout = 30 * time.Second

func main() {
	if err := newRootCmd().Execute(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func newRootCmd() *cobra.Command {
	rootCmd := &cobra.Command{
		Use:   "k8s-diag",
		Short: "Kubernetes cluster diagnostics scanner with unified patrol JSON output",
	}
	rootCmd.AddCommand(newScanCmd())
	return rootCmd
}

func newScanCmd() *cobra.Command {
	var (
		all        bool
		nodes      bool
		pods       bool
		workloads  bool
		events     bool
		namespace  string
		outputFmt  string
		kubeconfig string
		mock       bool
	)

	cmd := &cobra.Command{
		Use:   "scan",
		Short: "Scan cluster nodes, abnormal pods, unbounded workloads, and warning events",
		RunE: func(cmd *cobra.Command, args []string) error {
			if outputFmt != "table" && outputFmt != "json" {
				return fmt.Errorf("invalid --output %q: expected table or json", outputFmt)
			}

			if !all && !nodes && !pods && !workloads && !events {
				all = true
			}
			if all {
				nodes, pods, workloads, events = true, true, true, true
			}

			var (
				client kubernetes.Interface
				err    error
			)
			if mock {
				client = scanner.NewMockClientset()
			} else {
				client, err = buildClientset(kubeconfig)
				if err != nil {
					return err
				}
			}

			report, err := scanner.Run(context.Background(), client, scanner.Options{
				Namespace:      namespace,
				CheckNodes:     nodes,
				CheckPods:      pods,
				CheckWorkloads: workloads,
				CheckEvents:    events,
			})
			if err != nil {
				return err
			}

			if outputFmt == "json" {
				return output.RenderJSON(os.Stdout, report)
			}
			return output.RenderTable(os.Stdout, report)
		},
	}

	cmd.Flags().BoolVar(&all, "all", false, "Run all scanners (default when no individual flag is passed)")
	cmd.Flags().BoolVar(&nodes, "nodes", false, "Scan node readiness and pressure conditions")
	cmd.Flags().BoolVar(&pods, "pods", false, "Scan abnormal pods (Pending, CrashLoopBackOff, ImagePullBackOff, OOMKilled)")
	cmd.Flags().BoolVar(&workloads, "workloads", false, "Scan Deployments, StatefulSets, and DaemonSets missing resource requests/limits")
	cmd.Flags().BoolVar(&events, "events", false, "Scan and aggregate Warning events")
	cmd.Flags().StringVarP(&namespace, "namespace", "n", "", "Target namespace (empty means all namespaces)")
	cmd.Flags().StringVarP(&outputFmt, "output", "o", "table", "Output format: table or json")
	cmd.Flags().StringVar(&kubeconfig, "kubeconfig", "", "Path to kubeconfig file")
	cmd.Flags().BoolVar(&mock, "mock", false, "Use built-in fake clientset with fault fixtures")

	return cmd
}

func buildClientset(kubeconfig string) (kubernetes.Interface, error) {
	cfg, err := loadRestConfig(kubeconfig)
	if err != nil {
		return nil, fmt.Errorf("load kubernetes config: %w", err)
	}

	cs, err := kubernetes.NewForConfig(cfg)
	if err != nil {
		return nil, fmt.Errorf("create kubernetes client: %w", err)
	}
	return cs, nil
}

// loadRestConfig resolves the config like kubectl: --kubeconfig, then the KUBECONFIG
// path list, then ~/.kube/config, then in-cluster. Requests are bounded so an
// unreachable API server cannot hang the patrol run.
func loadRestConfig(kubeconfig string) (*rest.Config, error) {
	rules := clientcmd.NewDefaultClientConfigLoadingRules()
	rules.ExplicitPath = kubeconfig
	cfg, err := clientcmd.NewNonInteractiveDeferredLoadingClientConfig(rules, &clientcmd.ConfigOverrides{}).ClientConfig()
	if err != nil {
		return nil, err
	}
	cfg.Timeout = apiTimeout
	return cfg, nil
}
