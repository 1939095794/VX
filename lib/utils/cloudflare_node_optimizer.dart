import 'package:fixnum/fixnum.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tm/protos/vx/outbound/outbound.pb.dart' as outboundpb;
import 'package:tm/protos/vx/transport/dlhelper.pb.dart' as dlhelper;
import 'package:tm/protos/vx/transport/transport.pb.dart' as transportpb;

/// Per-node optimization tags.
///
/// Normal nodes are untouched. Nodes explicitly tagged as Cloudflare
/// (Cloudflare Pages / Workers tunnels) get transport optimizations tailored
/// to Cloudflare's edge: IPv4-first dialing, Mux connection reuse, TCP keepalive
/// and tuned socket buffers / dial timeout.
enum VxNodeTag { normal, cloudflare }

const String _kCloudflareTagPrefKey = 'vx_cloudflare_tagged_handler_ids';

String _encodeIds(Set<int> ids) {
  final sorted = ids.toList()..sort();
  return sorted.map((id) => id.toString()).join(',');
}

Set<int> _decodeIds(String raw) {
  if (raw.isEmpty) return <int>{};
  return raw
      .split(',')
      .map((s) => int.tryParse(s.trim()))
      .whereType<int>()
      .toSet();
}

/// Persisted, id-based node tag store (independent of the drift schema).
class NodeTagStore {
  NodeTagStore(this._pref);

  final SharedPreferences _pref;
  Set<int>? _cache;

  Set<int> _ids() {
    return _cache ??= _decodeIds(_pref.getString(_kCloudflareTagPrefKey) ?? '');
  }

  bool isCloudflare(int id) => _ids().contains(id);

  VxNodeTag tagOf(int id) =>
      isCloudflare(id) ? VxNodeTag.cloudflare : VxNodeTag.normal;

  Future<void> setTag(int id, VxNodeTag tag) async {
    final ids = Set<int>.from(_ids());
    if (tag == VxNodeTag.cloudflare) {
      ids.add(id);
    } else {
      ids.remove(id);
    }
    await _pref.setString(_kCloudflareTagPrefKey, _encodeIds(ids));
    _cache = ids;
  }

  Future<void> removeIds(Iterable<int> ids) async {
    if (ids.isEmpty) return;
    final current = Set<int>.from(_ids());
    final before = current.length;
    current.removeAll(ids);
    if (current.length == before) return;
    await _pref.setString(_kCloudflareTagPrefKey, _encodeIds(current));
    _cache = current;
  }

  Set<int> get cloudflareIds => Set<int>.from(_ids());
}

/// Global, in-memory tag store shared by the UI and config generation.
/// Initialized once at startup with the app SharedPreferences instance.
NodeTagStore? _nodeTagStore;

void initNodeTagStore(SharedPreferences pref) {
  _nodeTagStore = NodeTagStore(pref);
}

NodeTagStore? get nodeTagStore => _nodeTagStore;

VxNodeTag tagOfHandlerId(int id) =>
    _nodeTagStore?.isCloudflare(id) == true
        ? VxNodeTag.cloudflare
        : VxNodeTag.normal;

/// Applies Cloudflare Pages/Workers specific optimizations to a handler's
/// kernel config. Normal handlers are returned completely unchanged.
outboundpb.HandlerConfig optimizeHandlerConfig(
  outboundpb.HandlerConfig config,
  VxNodeTag tag,
) {
  if (tag != VxNodeTag.cloudflare) return config;
  final copy = config.deepCopy();
  final outboundpb.OutboundHandlerConfig target;
  if (copy.hasOutbound()) {
    target = copy.outbound;
  } else if (copy.hasChain() && copy.chain.handlers.isNotEmpty) {
    target = copy.chain.handlers.first;
  } else {
    return config;
  }

  // Cloudflare edge has flaky IPv6 from mainland networks; prefer IPv4.
  if (target.domainStrategy == outboundpb.DomainStrategy.Speed ||
      !target.hasDomainStrategy()) {
    target.domainStrategy = outboundpb.DomainStrategy.PreferIPv4;
  }

  // Reuse a small mux pool across CF Workers requests to amortize TLS/QUIC
  // handshakes without raising per-connection concurrency.
  if (!target.enableMux) {
    target.enableMux = true;
    target.muxConfig = outboundpb.MuxConfig(
      maxConnection: 1,
      maxConcurrency: 8,
    );
  }

  // Keepalive + larger buffers + faster dial timeout smooth out CF edge jitter.
  final socket = dlhelper.SocketConfig(
    tcpKeepAliveInterval: 15,
    tcpKeepAliveIdle: 30,
    rxBufSize: Int64(512 * 1024),
    txBufSize: Int64(512 * 1024),
    dialTimeout: 10,
  );
  if (target.hasTransport()) {
    target.transport.socket = socket;
  } else {
    target.transport = transportpb.TransportConfig(socket: socket);
  }
  return copy;
}
