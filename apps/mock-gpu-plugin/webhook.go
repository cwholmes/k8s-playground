package main

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"strconv"
	"strings"
)

const (
	AnnotationGPUCount    = "gpu.k8s-playground.io/count"
	AnnotationGPUResource = "gpu.k8s-playground.io/resource"
)

// Minimal AdmissionReview structs (admission.k8s.io/v1) so the webhook runs with zero k8s client deps.
type AdmissionReview struct {
	APIVersion string             `json:"apiVersion"`
	Kind       string             `json:"kind"`
	Request    *AdmissionRequest  `json:"request,omitempty"`
	Response   *AdmissionResponse `json:"response,omitempty"`
}

type AdmissionRequest struct {
	UID       string          `json:"uid"`
	Namespace string          `json:"namespace"`
	Object    json.RawMessage `json:"object"`
}

type AdmissionResponse struct {
	UID       string  `json:"uid"`
	Allowed   bool    `json:"allowed"`
	PatchType *string `json:"patchType,omitempty"`
	Patch     string  `json:"patch,omitempty"`
}

type podMeta struct {
	Metadata struct {
		Name        string            `json:"name"`
		Annotations map[string]string `json:"annotations"`
		Labels      map[string]string `json:"labels"`
	} `json:"metadata"`
	Spec struct {
		Containers []struct {
			Name      string `json:"name"`
			Resources struct {
				Requests map[string]string `json:"requests"`
				Limits   map[string]string `json:"limits"`
			} `json:"resources"`
		} `json:"containers"`
	} `json:"spec"`
}

type jsonPatchOp struct {
	Op    string `json:"op"`
	Path  string `json:"path"`
	Value any    `json:"value"`
}

func escapeJSONPointer(token string) string {
	token = strings.ReplaceAll(token, "~", "~0")
	return strings.ReplaceAll(token, "/", "~1")
}

// BuildVirtLauncherGPUPatch inspects a Pod (typically KubeVirt virt-launcher) and builds
// a RFC 6902 JSON Patch injecting the requested mock GPU extended resource into the
// compute container so kube-scheduler and kubelet enforce GPU placement via mock-gpu-plugin.
func BuildVirtLauncherGPUPatch(podRaw []byte, defaultResource string) ([]jsonPatchOp, error) {
	var pod podMeta
	if err := json.Unmarshal(podRaw, &pod); err != nil {
		return nil, fmt.Errorf("failed decoding pod: %w", err)
	}

	rawCount := strings.TrimSpace(pod.Metadata.Annotations[AnnotationGPUCount])
	if rawCount == "" {
		return nil, nil
	}
	count, err := strconv.Atoi(rawCount)
	if err != nil || count <= 0 {
		return nil, fmt.Errorf("invalid %s annotation %q", AnnotationGPUCount, rawCount)
	}

	resourceName := strings.TrimSpace(pod.Metadata.Annotations[AnnotationGPUResource])
	if resourceName == "" {
		if defaultResource != "" {
			resourceName = defaultResource
		} else {
			resourceName = "nvidia.com/gpu"
		}
	}

	if len(pod.Spec.Containers) == 0 {
		return nil, nil
	}

	targetIdx := 0
	for i, c := range pod.Spec.Containers {
		if c.Name == "compute" {
			targetIdx = i
			break
		}
	}

	target := pod.Spec.Containers[targetIdx]
	escapedRes := escapeJSONPointer(resourceName)
	qty := strconv.Itoa(count)
	var ops []jsonPatchOp

	if target.Resources.Requests == nil && target.Resources.Limits == nil {
		ops = append(ops, jsonPatchOp{
			Op:   "add",
			Path: fmt.Sprintf("/spec/containers/%d/resources", targetIdx),
			Value: map[string]any{
				"requests": map[string]string{resourceName: qty},
				"limits":   map[string]string{resourceName: qty},
			},
		})
		return ops, nil
	}

	if target.Resources.Requests == nil {
		ops = append(ops, jsonPatchOp{
			Op:    "add",
			Path:  fmt.Sprintf("/spec/containers/%d/resources/requests", targetIdx),
			Value: map[string]string{resourceName: qty},
		})
	} else {
		ops = append(ops, jsonPatchOp{
			Op:    "add",
			Path:  fmt.Sprintf("/spec/containers/%d/resources/requests/%s", targetIdx, escapedRes),
			Value: qty,
		})
	}

	if target.Resources.Limits == nil {
		ops = append(ops, jsonPatchOp{
			Op:    "add",
			Path:  fmt.Sprintf("/spec/containers/%d/resources/limits", targetIdx),
			Value: map[string]string{resourceName: qty},
		})
	} else {
		ops = append(ops, jsonPatchOp{
			Op:    "add",
			Path:  fmt.Sprintf("/spec/containers/%d/resources/limits/%s", targetIdx, escapedRes),
			Value: qty,
		})
	}

	return ops, nil
}

// NewWebhookHTTPMux serves the Kubernetes MutatingAdmissionWebhook for KubeVirt virt-launcher pods.
func NewWebhookHTTPMux(defaultResource string) *http.ServeMux {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, http.StatusOK, map[string]string{"status": "ok", "mode": "webhook"})
	})

	mux.HandleFunc("/mutate", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			writeJSON(w, http.StatusMethodNotAllowed, map[string]string{"error": "method not allowed"})
			return
		}
		body, err := io.ReadAll(io.LimitReader(r.Body, 4<<20))
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": err.Error()})
			return
		}

		var review AdmissionReview
		if err := json.Unmarshal(body, &review); err != nil || review.Request == nil {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid AdmissionReview payload"})
			return
		}

		resp := &AdmissionResponse{
			UID:     review.Request.UID,
			Allowed: true,
		}

		ops, err := BuildVirtLauncherGPUPatch(review.Request.Object, defaultResource)
		if err != nil {
			log.Printf("[GPU-WEBHOOK] skipping patch for uid=%s: %v", review.Request.UID, err)
		} else if len(ops) > 0 {
			patchBytes, marshalErr := json.Marshal(ops)
			if marshalErr == nil {
				pt := "JSONPatch"
				resp.PatchType = &pt
				resp.Patch = base64.StdEncoding.EncodeToString(patchBytes)
				log.Printf("[GPU-WEBHOOK] injected mock GPU resource into virt-launcher pod (uid=%s, ns=%s)",
					review.Request.UID, review.Request.Namespace)
			}
		}

		out := AdmissionReview{
			APIVersion: review.APIVersion,
			Kind:       review.Kind,
			Response:   resp,
		}
		if out.APIVersion == "" {
			out.APIVersion = "admission.k8s.io/v1"
		}
		if out.Kind == "" {
			out.Kind = "AdmissionReview"
		}
		writeJSON(w, http.StatusOK, out)
	})

	return mux
}
