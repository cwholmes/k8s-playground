package main

import (
	"context"
	"fmt"
	"sort"

	"google.golang.org/grpc"
	"google.golang.org/grpc/encoding"
	"google.golang.org/protobuf/encoding/protowire"
	"google.golang.org/protobuf/proto"
)

const (
	// DevicePluginVersion matches k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1.Version.
	DevicePluginVersion = "v1beta1"
	// HealthHealthy matches v1beta1.Healthy.
	HealthHealthy = "Healthy"
	// HealthUnhealthy matches v1beta1.Unhealthy.
	HealthUnhealthy = "Unhealthy"
)

// wireMessage is implemented by our wire-compatible Kubernetes deviceplugin/v1beta1 messages.
type wireMessage interface {
	MarshalWire() ([]byte, error)
	UnmarshalWire([]byte) error
}

// wireProtoCodec registers as the standard gRPC "proto" codec so kubelet and this plugin
// exchange exact protobuf wire payloads over application/grpc+proto.
type wireProtoCodec struct{}

func (wireProtoCodec) Name() string { return "proto" }

func (wireProtoCodec) Marshal(v any) ([]byte, error) {
	if wm, ok := v.(wireMessage); ok {
		return wm.MarshalWire()
	}
	if pm, ok := v.(proto.Message); ok {
		return proto.Marshal(pm)
	}
	return nil, fmt.Errorf("wireProtoCodec: unsupported marshal type %T", v)
}

func (wireProtoCodec) Unmarshal(data []byte, v any) error {
	if wm, ok := v.(wireMessage); ok {
		return wm.UnmarshalWire(data)
	}
	if pm, ok := v.(proto.Message); ok {
		return proto.Unmarshal(data, pm)
	}
	return fmt.Errorf("wireProtoCodec: unsupported unmarshal type %T", v)
}

func init() {
	encoding.RegisterCodec(wireProtoCodec{})
}

// -----------------------------------------------------------------------------
// Kubernetes deviceplugin/v1beta1 wire-compatible protobuf message definitions
// -----------------------------------------------------------------------------

type Empty struct{}

func (*Empty) MarshalWire() ([]byte, error) { return nil, nil }
func (*Empty) UnmarshalWire([]byte) error   { return nil }

type DevicePluginOptions struct {
	PreStartRequired                bool
	GetPreferredAllocationAvailable bool
}

func (m *DevicePluginOptions) MarshalWire() ([]byte, error) {
	var b []byte
	if m.PreStartRequired {
		b = protowire.AppendTag(b, 1, protowire.VarintType)
		b = protowire.AppendVarint(b, 1)
	}
	if m.GetPreferredAllocationAvailable {
		b = protowire.AppendTag(b, 2, protowire.VarintType)
		b = protowire.AppendVarint(b, 1)
	}
	return b, nil
}

func (m *DevicePluginOptions) UnmarshalWire(b []byte) error {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return protowire.ParseError(n)
		}
		b = b[n:]
		switch num {
		case 1:
			v, vn := protowire.ConsumeVarint(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			m.PreStartRequired = v != 0
			b = b[vn:]
		case 2:
			v, vn := protowire.ConsumeVarint(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			m.GetPreferredAllocationAvailable = v != 0
			b = b[vn:]
		default:
			sn := protowire.ConsumeFieldValue(num, typ, b)
			if sn < 0 {
				return protowire.ParseError(sn)
			}
			b = b[sn:]
		}
	}
	return nil
}

type RegisterRequest struct {
	Version      string
	Endpoint     string
	ResourceName string
	Options      *DevicePluginOptions
}

func (m *RegisterRequest) MarshalWire() ([]byte, error) {
	var b []byte
	if m.Version != "" {
		b = protowire.AppendTag(b, 1, protowire.BytesType)
		b = protowire.AppendString(b, m.Version)
	}
	if m.Endpoint != "" {
		b = protowire.AppendTag(b, 2, protowire.BytesType)
		b = protowire.AppendString(b, m.Endpoint)
	}
	if m.ResourceName != "" {
		b = protowire.AppendTag(b, 3, protowire.BytesType)
		b = protowire.AppendString(b, m.ResourceName)
	}
	if m.Options != nil {
		sub, err := m.Options.MarshalWire()
		if err != nil {
			return nil, err
		}
		b = protowire.AppendTag(b, 4, protowire.BytesType)
		b = protowire.AppendBytes(b, sub)
	}
	return b, nil
}

func (m *RegisterRequest) UnmarshalWire(b []byte) error {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return protowire.ParseError(n)
		}
		b = b[n:]
		switch num {
		case 1:
			v, vn := protowire.ConsumeString(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			m.Version = v
			b = b[vn:]
		case 2:
			v, vn := protowire.ConsumeString(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			m.Endpoint = v
			b = b[vn:]
		case 3:
			v, vn := protowire.ConsumeString(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			m.ResourceName = v
			b = b[vn:]
		case 4:
			sub, vn := protowire.ConsumeBytes(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			opt := &DevicePluginOptions{}
			if err := opt.UnmarshalWire(sub); err != nil {
				return err
			}
			m.Options = opt
			b = b[vn:]
		default:
			sn := protowire.ConsumeFieldValue(num, typ, b)
			if sn < 0 {
				return protowire.ParseError(sn)
			}
			b = b[sn:]
		}
	}
	return nil
}

type NUMANode struct {
	ID int64
}

func (m *NUMANode) MarshalWire() ([]byte, error) {
	var b []byte
	if m.ID != 0 {
		b = protowire.AppendTag(b, 1, protowire.VarintType)
		b = protowire.AppendVarint(b, uint64(m.ID))
	}
	return b, nil
}

func (m *NUMANode) UnmarshalWire(b []byte) error {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return protowire.ParseError(n)
		}
		b = b[n:]
		if num == 1 {
			v, vn := protowire.ConsumeVarint(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			m.ID = int64(v)
			b = b[vn:]
		} else {
			sn := protowire.ConsumeFieldValue(num, typ, b)
			if sn < 0 {
				return protowire.ParseError(sn)
			}
			b = b[sn:]
		}
	}
	return nil
}

type TopologyInfo struct {
	Nodes []*NUMANode
}

func (m *TopologyInfo) MarshalWire() ([]byte, error) {
	var b []byte
	for _, node := range m.Nodes {
		sub, err := node.MarshalWire()
		if err != nil {
			return nil, err
		}
		b = protowire.AppendTag(b, 1, protowire.BytesType)
		b = protowire.AppendBytes(b, sub)
	}
	return b, nil
}

func (m *TopologyInfo) UnmarshalWire(b []byte) error {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return protowire.ParseError(n)
		}
		b = b[n:]
		if num == 1 {
			sub, vn := protowire.ConsumeBytes(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			node := &NUMANode{}
			if err := node.UnmarshalWire(sub); err != nil {
				return err
			}
			m.Nodes = append(m.Nodes, node)
			b = b[vn:]
		} else {
			sn := protowire.ConsumeFieldValue(num, typ, b)
			if sn < 0 {
				return protowire.ParseError(sn)
			}
			b = b[sn:]
		}
	}
	return nil
}

type Device struct {
	ID       string
	Health   string
	Topology *TopologyInfo
}

func (m *Device) MarshalWire() ([]byte, error) {
	var b []byte
	if m.ID != "" {
		b = protowire.AppendTag(b, 1, protowire.BytesType)
		b = protowire.AppendString(b, m.ID)
	}
	if m.Health != "" {
		b = protowire.AppendTag(b, 2, protowire.BytesType)
		b = protowire.AppendString(b, m.Health)
	}
	if m.Topology != nil {
		sub, err := m.Topology.MarshalWire()
		if err != nil {
			return nil, err
		}
		b = protowire.AppendTag(b, 3, protowire.BytesType)
		b = protowire.AppendBytes(b, sub)
	}
	return b, nil
}

func (m *Device) UnmarshalWire(b []byte) error {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return protowire.ParseError(n)
		}
		b = b[n:]
		switch num {
		case 1:
			v, vn := protowire.ConsumeString(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			m.ID = v
			b = b[vn:]
		case 2:
			v, vn := protowire.ConsumeString(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			m.Health = v
			b = b[vn:]
		case 3:
			sub, vn := protowire.ConsumeBytes(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			t := &TopologyInfo{}
			if err := t.UnmarshalWire(sub); err != nil {
				return err
			}
			m.Topology = t
			b = b[vn:]
		default:
			sn := protowire.ConsumeFieldValue(num, typ, b)
			if sn < 0 {
				return protowire.ParseError(sn)
			}
			b = b[sn:]
		}
	}
	return nil
}

type ListAndWatchResponse struct {
	Devices []*Device
}

func (m *ListAndWatchResponse) MarshalWire() ([]byte, error) {
	var b []byte
	for _, dev := range m.Devices {
		sub, err := dev.MarshalWire()
		if err != nil {
			return nil, err
		}
		b = protowire.AppendTag(b, 1, protowire.BytesType)
		b = protowire.AppendBytes(b, sub)
	}
	return b, nil
}

func (m *ListAndWatchResponse) UnmarshalWire(b []byte) error {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return protowire.ParseError(n)
		}
		b = b[n:]
		if num == 1 {
			sub, vn := protowire.ConsumeBytes(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			dev := &Device{}
			if err := dev.UnmarshalWire(sub); err != nil {
				return err
			}
			m.Devices = append(m.Devices, dev)
			b = b[vn:]
		} else {
			sn := protowire.ConsumeFieldValue(num, typ, b)
			if sn < 0 {
				return protowire.ParseError(sn)
			}
			b = b[sn:]
		}
	}
	return nil
}

type ContainerPreferredAllocationRequest struct {
	AvailableDeviceIDs   []string
	MustIncludeDeviceIDs []string
	AllocationSize       int32
}

func (m *ContainerPreferredAllocationRequest) MarshalWire() ([]byte, error) {
	var b []byte
	for _, id := range m.AvailableDeviceIDs {
		b = protowire.AppendTag(b, 1, protowire.BytesType)
		b = protowire.AppendString(b, id)
	}
	for _, id := range m.MustIncludeDeviceIDs {
		b = protowire.AppendTag(b, 2, protowire.BytesType)
		b = protowire.AppendString(b, id)
	}
	if m.AllocationSize != 0 {
		b = protowire.AppendTag(b, 3, protowire.VarintType)
		b = protowire.AppendVarint(b, uint64(m.AllocationSize))
	}
	return b, nil
}

func (m *ContainerPreferredAllocationRequest) UnmarshalWire(b []byte) error {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return protowire.ParseError(n)
		}
		b = b[n:]
		switch num {
		case 1:
			v, vn := protowire.ConsumeString(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			m.AvailableDeviceIDs = append(m.AvailableDeviceIDs, v)
			b = b[vn:]
		case 2:
			v, vn := protowire.ConsumeString(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			m.MustIncludeDeviceIDs = append(m.MustIncludeDeviceIDs, v)
			b = b[vn:]
		case 3:
			v, vn := protowire.ConsumeVarint(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			m.AllocationSize = int32(v)
			b = b[vn:]
		default:
			sn := protowire.ConsumeFieldValue(num, typ, b)
			if sn < 0 {
				return protowire.ParseError(sn)
			}
			b = b[sn:]
		}
	}
	return nil
}

type PreferredAllocationRequest struct {
	ContainerRequests []*ContainerPreferredAllocationRequest
}

func (m *PreferredAllocationRequest) MarshalWire() ([]byte, error) {
	var b []byte
	for _, cr := range m.ContainerRequests {
		sub, err := cr.MarshalWire()
		if err != nil {
			return nil, err
		}
		b = protowire.AppendTag(b, 1, protowire.BytesType)
		b = protowire.AppendBytes(b, sub)
	}
	return b, nil
}

func (m *PreferredAllocationRequest) UnmarshalWire(b []byte) error {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return protowire.ParseError(n)
		}
		b = b[n:]
		if num == 1 {
			sub, vn := protowire.ConsumeBytes(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			cr := &ContainerPreferredAllocationRequest{}
			if err := cr.UnmarshalWire(sub); err != nil {
				return err
			}
			m.ContainerRequests = append(m.ContainerRequests, cr)
			b = b[vn:]
		} else {
			sn := protowire.ConsumeFieldValue(num, typ, b)
			if sn < 0 {
				return protowire.ParseError(sn)
			}
			b = b[sn:]
		}
	}
	return nil
}

type ContainerPreferredAllocationResponse struct {
	DeviceIDs []string
}

func (m *ContainerPreferredAllocationResponse) MarshalWire() ([]byte, error) {
	var b []byte
	for _, id := range m.DeviceIDs {
		b = protowire.AppendTag(b, 1, protowire.BytesType)
		b = protowire.AppendString(b, id)
	}
	return b, nil
}

func (m *ContainerPreferredAllocationResponse) UnmarshalWire(b []byte) error {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return protowire.ParseError(n)
		}
		b = b[n:]
		if num == 1 {
			v, vn := protowire.ConsumeString(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			m.DeviceIDs = append(m.DeviceIDs, v)
			b = b[vn:]
		} else {
			sn := protowire.ConsumeFieldValue(num, typ, b)
			if sn < 0 {
				return protowire.ParseError(sn)
			}
			b = b[sn:]
		}
	}
	return nil
}

type PreferredAllocationResponse struct {
	ContainerResponses []*ContainerPreferredAllocationResponse
}

func (m *PreferredAllocationResponse) MarshalWire() ([]byte, error) {
	var b []byte
	for _, cr := range m.ContainerResponses {
		sub, err := cr.MarshalWire()
		if err != nil {
			return nil, err
		}
		b = protowire.AppendTag(b, 1, protowire.BytesType)
		b = protowire.AppendBytes(b, sub)
	}
	return b, nil
}

func (m *PreferredAllocationResponse) UnmarshalWire(b []byte) error {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return protowire.ParseError(n)
		}
		b = b[n:]
		if num == 1 {
			sub, vn := protowire.ConsumeBytes(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			cr := &ContainerPreferredAllocationResponse{}
			if err := cr.UnmarshalWire(sub); err != nil {
				return err
			}
			m.ContainerResponses = append(m.ContainerResponses, cr)
			b = b[vn:]
		} else {
			sn := protowire.ConsumeFieldValue(num, typ, b)
			if sn < 0 {
				return protowire.ParseError(sn)
			}
			b = b[sn:]
		}
	}
	return nil
}

type ContainerAllocateRequest struct {
	DevicesIDs []string
}

func (m *ContainerAllocateRequest) MarshalWire() ([]byte, error) {
	var b []byte
	for _, id := range m.DevicesIDs {
		b = protowire.AppendTag(b, 1, protowire.BytesType)
		b = protowire.AppendString(b, id)
	}
	return b, nil
}

func (m *ContainerAllocateRequest) UnmarshalWire(b []byte) error {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return protowire.ParseError(n)
		}
		b = b[n:]
		if num == 1 {
			v, vn := protowire.ConsumeString(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			m.DevicesIDs = append(m.DevicesIDs, v)
			b = b[vn:]
		} else {
			sn := protowire.ConsumeFieldValue(num, typ, b)
			if sn < 0 {
				return protowire.ParseError(sn)
			}
			b = b[sn:]
		}
	}
	return nil
}

type AllocateRequest struct {
	ContainerRequests []*ContainerAllocateRequest
}

func (m *AllocateRequest) MarshalWire() ([]byte, error) {
	var b []byte
	for _, cr := range m.ContainerRequests {
		sub, err := cr.MarshalWire()
		if err != nil {
			return nil, err
		}
		b = protowire.AppendTag(b, 1, protowire.BytesType)
		b = protowire.AppendBytes(b, sub)
	}
	return b, nil
}

func (m *AllocateRequest) UnmarshalWire(b []byte) error {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return protowire.ParseError(n)
		}
		b = b[n:]
		if num == 1 {
			sub, vn := protowire.ConsumeBytes(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			cr := &ContainerAllocateRequest{}
			if err := cr.UnmarshalWire(sub); err != nil {
				return err
			}
			m.ContainerRequests = append(m.ContainerRequests, cr)
			b = b[vn:]
		} else {
			sn := protowire.ConsumeFieldValue(num, typ, b)
			if sn < 0 {
				return protowire.ParseError(sn)
			}
			b = b[sn:]
		}
	}
	return nil
}

type Mount struct {
	ContainerPath string
	HostPath      string
	ReadOnly      bool
}

func (m *Mount) MarshalWire() ([]byte, error) {
	var b []byte
	if m.ContainerPath != "" {
		b = protowire.AppendTag(b, 1, protowire.BytesType)
		b = protowire.AppendString(b, m.ContainerPath)
	}
	if m.HostPath != "" {
		b = protowire.AppendTag(b, 2, protowire.BytesType)
		b = protowire.AppendString(b, m.HostPath)
	}
	if m.ReadOnly {
		b = protowire.AppendTag(b, 3, protowire.VarintType)
		b = protowire.AppendVarint(b, 1)
	}
	return b, nil
}

func (m *Mount) UnmarshalWire(b []byte) error {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return protowire.ParseError(n)
		}
		b = b[n:]
		switch num {
		case 1:
			v, vn := protowire.ConsumeString(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			m.ContainerPath = v
			b = b[vn:]
		case 2:
			v, vn := protowire.ConsumeString(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			m.HostPath = v
			b = b[vn:]
		case 3:
			v, vn := protowire.ConsumeVarint(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			m.ReadOnly = v != 0
			b = b[vn:]
		default:
			sn := protowire.ConsumeFieldValue(num, typ, b)
			if sn < 0 {
				return protowire.ParseError(sn)
			}
			b = b[sn:]
		}
	}
	return nil
}

type ContainerAllocateResponse struct {
	Envs        map[string]string
	Mounts      []*Mount
	Annotations map[string]string
}

func appendStringMap(b []byte, fieldNum protowire.Number, kv map[string]string) []byte {
	if len(kv) == 0 {
		return b
	}
	keys := make([]string, 0, len(kv))
	for k := range kv {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		var entry []byte
		entry = protowire.AppendTag(entry, 1, protowire.BytesType)
		entry = protowire.AppendString(entry, k)
		entry = protowire.AppendTag(entry, 2, protowire.BytesType)
		entry = protowire.AppendString(entry, kv[k])
		b = protowire.AppendTag(b, fieldNum, protowire.BytesType)
		b = protowire.AppendBytes(b, entry)
	}
	return b
}

func consumeStringMapEntry(sub []byte) (string, string, error) {
	var k, v string
	for len(sub) > 0 {
		num, typ, n := protowire.ConsumeTag(sub)
		if n < 0 {
			return "", "", protowire.ParseError(n)
		}
		sub = sub[n:]
		switch num {
		case 1:
			s, vn := protowire.ConsumeString(sub)
			if vn < 0 {
				return "", "", protowire.ParseError(vn)
			}
			k = s
			sub = sub[vn:]
		case 2:
			s, vn := protowire.ConsumeString(sub)
			if vn < 0 {
				return "", "", protowire.ParseError(vn)
			}
			v = s
			sub = sub[vn:]
		default:
			sn := protowire.ConsumeFieldValue(num, typ, sub)
			if sn < 0 {
				return "", "", protowire.ParseError(sn)
			}
			sub = sub[sn:]
		}
	}
	return k, v, nil
}

func (m *ContainerAllocateResponse) MarshalWire() ([]byte, error) {
	var b []byte
	b = appendStringMap(b, 1, m.Envs)
	for _, mt := range m.Mounts {
		sub, err := mt.MarshalWire()
		if err != nil {
			return nil, err
		}
		b = protowire.AppendTag(b, 2, protowire.BytesType)
		b = protowire.AppendBytes(b, sub)
	}
	b = appendStringMap(b, 4, m.Annotations)
	return b, nil
}

func (m *ContainerAllocateResponse) UnmarshalWire(b []byte) error {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return protowire.ParseError(n)
		}
		b = b[n:]
		switch num {
		case 1:
			sub, vn := protowire.ConsumeBytes(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			k, v, err := consumeStringMapEntry(sub)
			if err != nil {
				return err
			}
			if m.Envs == nil {
				m.Envs = make(map[string]string)
			}
			m.Envs[k] = v
			b = b[vn:]
		case 2:
			sub, vn := protowire.ConsumeBytes(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			mt := &Mount{}
			if err := mt.UnmarshalWire(sub); err != nil {
				return err
			}
			m.Mounts = append(m.Mounts, mt)
			b = b[vn:]
		case 4:
			sub, vn := protowire.ConsumeBytes(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			k, v, err := consumeStringMapEntry(sub)
			if err != nil {
				return err
			}
			if m.Annotations == nil {
				m.Annotations = make(map[string]string)
			}
			m.Annotations[k] = v
			b = b[vn:]
		default:
			sn := protowire.ConsumeFieldValue(num, typ, b)
			if sn < 0 {
				return protowire.ParseError(sn)
			}
			b = b[sn:]
		}
	}
	return nil
}

type AllocateResponse struct {
	ContainerResponses []*ContainerAllocateResponse
}

func (m *AllocateResponse) MarshalWire() ([]byte, error) {
	var b []byte
	for _, cr := range m.ContainerResponses {
		sub, err := cr.MarshalWire()
		if err != nil {
			return nil, err
		}
		b = protowire.AppendTag(b, 1, protowire.BytesType)
		b = protowire.AppendBytes(b, sub)
	}
	return b, nil
}

func (m *AllocateResponse) UnmarshalWire(b []byte) error {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return protowire.ParseError(n)
		}
		b = b[n:]
		if num == 1 {
			sub, vn := protowire.ConsumeBytes(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			cr := &ContainerAllocateResponse{}
			if err := cr.UnmarshalWire(sub); err != nil {
				return err
			}
			m.ContainerResponses = append(m.ContainerResponses, cr)
			b = b[vn:]
		} else {
			sn := protowire.ConsumeFieldValue(num, typ, b)
			if sn < 0 {
				return protowire.ParseError(sn)
			}
			b = b[sn:]
		}
	}
	return nil
}

type PreStartContainerRequest struct {
	DevicesIDs []string
}

func (m *PreStartContainerRequest) MarshalWire() ([]byte, error) {
	var b []byte
	for _, id := range m.DevicesIDs {
		b = protowire.AppendTag(b, 1, protowire.BytesType)
		b = protowire.AppendString(b, id)
	}
	return b, nil
}

func (m *PreStartContainerRequest) UnmarshalWire(b []byte) error {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return protowire.ParseError(n)
		}
		b = b[n:]
		if num == 1 {
			v, vn := protowire.ConsumeString(b)
			if vn < 0 {
				return protowire.ParseError(vn)
			}
			m.DevicesIDs = append(m.DevicesIDs, v)
			b = b[vn:]
		} else {
			sn := protowire.ConsumeFieldValue(num, typ, b)
			if sn < 0 {
				return protowire.ParseError(sn)
			}
			b = b[sn:]
		}
	}
	return nil
}

type PreStartContainerResponse struct{}

func (*PreStartContainerResponse) MarshalWire() ([]byte, error) { return nil, nil }
func (*PreStartContainerResponse) UnmarshalWire([]byte) error   { return nil }

// -----------------------------------------------------------------------------
// gRPC Service Descriptors & Client/Server Interfaces
// -----------------------------------------------------------------------------

type RegistrationClient interface {
	Register(ctx context.Context, in *RegisterRequest, opts ...grpc.CallOption) (*Empty, error)
}

type registrationClient struct {
	cc grpc.ClientConnInterface
}

func NewRegistrationClient(cc grpc.ClientConnInterface) RegistrationClient {
	return &registrationClient{cc: cc}
}

func (c *registrationClient) Register(ctx context.Context, in *RegisterRequest, opts ...grpc.CallOption) (*Empty, error) {
	out := new(Empty)
	err := c.cc.Invoke(ctx, "/v1beta1.Registration/Register", in, out, opts...)
	if err != nil {
		return nil, err
	}
	return out, nil
}

type RegistrationServer interface {
	Register(context.Context, *RegisterRequest) (*Empty, error)
}

func RegisterRegistrationServer(s grpc.ServiceRegistrar, srv RegistrationServer) {
	s.RegisterService(&grpc.ServiceDesc{
		ServiceName: "v1beta1.Registration",
		HandlerType: (*RegistrationServer)(nil),
		Methods: []grpc.MethodDesc{
			{
				MethodName: "Register",
				Handler: func(srv any, ctx context.Context, dec func(any) error, interceptor grpc.UnaryServerInterceptor) (any, error) {
					in := new(RegisterRequest)
					if err := dec(in); err != nil {
						return nil, err
					}
					if interceptor == nil {
						return srv.(RegistrationServer).Register(ctx, in)
					}
					info := &grpc.UnaryServerInfo{Server: srv, FullMethod: "/v1beta1.Registration/Register"}
					handler := func(ctx context.Context, req any) (any, error) {
						return srv.(RegistrationServer).Register(ctx, req.(*RegisterRequest))
					}
					return interceptor(ctx, in, info, handler)
				},
			},
		},
	}, srv)
}

type DevicePlugin_ListAndWatchServer interface {
	Send(*ListAndWatchResponse) error
	grpc.ServerStream
}

type devicePluginListAndWatchServer struct {
	grpc.ServerStream
}

func (x *devicePluginListAndWatchServer) Send(m *ListAndWatchResponse) error {
	return x.ServerStream.SendMsg(m)
}

type DevicePlugin_ListAndWatchClient interface {
	Recv() (*ListAndWatchResponse, error)
	grpc.ClientStream
}

type devicePluginListAndWatchClient struct {
	grpc.ClientStream
}

func (x *devicePluginListAndWatchClient) Recv() (*ListAndWatchResponse, error) {
	m := new(ListAndWatchResponse)
	if err := x.ClientStream.RecvMsg(m); err != nil {
		return nil, err
	}
	return m, nil
}

type DevicePluginClient interface {
	GetDevicePluginOptions(ctx context.Context, in *Empty, opts ...grpc.CallOption) (*DevicePluginOptions, error)
	ListAndWatch(ctx context.Context, in *Empty, opts ...grpc.CallOption) (DevicePlugin_ListAndWatchClient, error)
	GetPreferredAllocation(ctx context.Context, in *PreferredAllocationRequest, opts ...grpc.CallOption) (*PreferredAllocationResponse, error)
	Allocate(ctx context.Context, in *AllocateRequest, opts ...grpc.CallOption) (*AllocateResponse, error)
	PreStartContainer(ctx context.Context, in *PreStartContainerRequest, opts ...grpc.CallOption) (*PreStartContainerResponse, error)
}

type devicePluginClient struct {
	cc grpc.ClientConnInterface
}

func NewDevicePluginClient(cc grpc.ClientConnInterface) DevicePluginClient {
	return &devicePluginClient{cc: cc}
}

func (c *devicePluginClient) GetDevicePluginOptions(ctx context.Context, in *Empty, opts ...grpc.CallOption) (*DevicePluginOptions, error) {
	out := new(DevicePluginOptions)
	if err := c.cc.Invoke(ctx, "/v1beta1.DevicePlugin/GetDevicePluginOptions", in, out, opts...); err != nil {
		return nil, err
	}
	return out, nil
}

func (c *devicePluginClient) ListAndWatch(ctx context.Context, in *Empty, opts ...grpc.CallOption) (DevicePlugin_ListAndWatchClient, error) {
	stream, err := c.cc.NewStream(ctx, &grpc.StreamDesc{StreamName: "ListAndWatch", ServerStreams: true}, "/v1beta1.DevicePlugin/ListAndWatch", opts...)
	if err != nil {
		return nil, err
	}
	if err := stream.SendMsg(in); err != nil {
		return nil, err
	}
	if err := stream.CloseSend(); err != nil {
		return nil, err
	}
	return &devicePluginListAndWatchClient{stream}, nil
}

func (c *devicePluginClient) GetPreferredAllocation(ctx context.Context, in *PreferredAllocationRequest, opts ...grpc.CallOption) (*PreferredAllocationResponse, error) {
	out := new(PreferredAllocationResponse)
	if err := c.cc.Invoke(ctx, "/v1beta1.DevicePlugin/GetPreferredAllocation", in, out, opts...); err != nil {
		return nil, err
	}
	return out, nil
}

func (c *devicePluginClient) Allocate(ctx context.Context, in *AllocateRequest, opts ...grpc.CallOption) (*AllocateResponse, error) {
	out := new(AllocateResponse)
	if err := c.cc.Invoke(ctx, "/v1beta1.DevicePlugin/Allocate", in, out, opts...); err != nil {
		return nil, err
	}
	return out, nil
}

func (c *devicePluginClient) PreStartContainer(ctx context.Context, in *PreStartContainerRequest, opts ...grpc.CallOption) (*PreStartContainerResponse, error) {
	out := new(PreStartContainerResponse)
	if err := c.cc.Invoke(ctx, "/v1beta1.DevicePlugin/PreStartContainer", in, out, opts...); err != nil {
		return nil, err
	}
	return out, nil
}

type DevicePluginServer interface {
	GetDevicePluginOptions(context.Context, *Empty) (*DevicePluginOptions, error)
	ListAndWatch(*Empty, DevicePlugin_ListAndWatchServer) error
	GetPreferredAllocation(context.Context, *PreferredAllocationRequest) (*PreferredAllocationResponse, error)
	Allocate(context.Context, *AllocateRequest) (*AllocateResponse, error)
	PreStartContainer(context.Context, *PreStartContainerRequest) (*PreStartContainerResponse, error)
}

func RegisterDevicePluginServer(s grpc.ServiceRegistrar, srv DevicePluginServer) {
	s.RegisterService(&grpc.ServiceDesc{
		ServiceName: "v1beta1.DevicePlugin",
		HandlerType: (*DevicePluginServer)(nil),
		Methods: []grpc.MethodDesc{
			{
				MethodName: "GetDevicePluginOptions",
				Handler: func(srv any, ctx context.Context, dec func(any) error, interceptor grpc.UnaryServerInterceptor) (any, error) {
					in := new(Empty)
					if err := dec(in); err != nil {
						return nil, err
					}
					if interceptor == nil {
						return srv.(DevicePluginServer).GetDevicePluginOptions(ctx, in)
					}
					info := &grpc.UnaryServerInfo{Server: srv, FullMethod: "/v1beta1.DevicePlugin/GetDevicePluginOptions"}
					return interceptor(ctx, in, info, func(ctx context.Context, req any) (any, error) {
						return srv.(DevicePluginServer).GetDevicePluginOptions(ctx, req.(*Empty))
					})
				},
			},
			{
				MethodName: "GetPreferredAllocation",
				Handler: func(srv any, ctx context.Context, dec func(any) error, interceptor grpc.UnaryServerInterceptor) (any, error) {
					in := new(PreferredAllocationRequest)
					if err := dec(in); err != nil {
						return nil, err
					}
					if interceptor == nil {
						return srv.(DevicePluginServer).GetPreferredAllocation(ctx, in)
					}
					info := &grpc.UnaryServerInfo{Server: srv, FullMethod: "/v1beta1.DevicePlugin/GetPreferredAllocation"}
					return interceptor(ctx, in, info, func(ctx context.Context, req any) (any, error) {
						return srv.(DevicePluginServer).GetPreferredAllocation(ctx, req.(*PreferredAllocationRequest))
					})
				},
			},
			{
				MethodName: "Allocate",
				Handler: func(srv any, ctx context.Context, dec func(any) error, interceptor grpc.UnaryServerInterceptor) (any, error) {
					in := new(AllocateRequest)
					if err := dec(in); err != nil {
						return nil, err
					}
					if interceptor == nil {
						return srv.(DevicePluginServer).Allocate(ctx, in)
					}
					info := &grpc.UnaryServerInfo{Server: srv, FullMethod: "/v1beta1.DevicePlugin/Allocate"}
					return interceptor(ctx, in, info, func(ctx context.Context, req any) (any, error) {
						return srv.(DevicePluginServer).Allocate(ctx, req.(*AllocateRequest))
					})
				},
			},
			{
				MethodName: "PreStartContainer",
				Handler: func(srv any, ctx context.Context, dec func(any) error, interceptor grpc.UnaryServerInterceptor) (any, error) {
					in := new(PreStartContainerRequest)
					if err := dec(in); err != nil {
						return nil, err
					}
					if interceptor == nil {
						return srv.(DevicePluginServer).PreStartContainer(ctx, in)
					}
					info := &grpc.UnaryServerInfo{Server: srv, FullMethod: "/v1beta1.DevicePlugin/PreStartContainer"}
					return interceptor(ctx, in, info, func(ctx context.Context, req any) (any, error) {
						return srv.(DevicePluginServer).PreStartContainer(ctx, req.(*PreStartContainerRequest))
					})
				},
			},
		},
		Streams: []grpc.StreamDesc{
			{
				StreamName:    "ListAndWatch",
				ServerStreams: true,
				Handler: func(srv any, stream grpc.ServerStream) error {
					in := new(Empty)
					if err := stream.RecvMsg(in); err != nil {
						return err
					}
					return srv.(DevicePluginServer).ListAndWatch(in, &devicePluginListAndWatchServer{stream})
				},
			},
		},
	}, srv)
}
