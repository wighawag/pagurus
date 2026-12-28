// The node's C ABI (rust/src/lib.rs), bound to the code asset the build hook
// (hook/build.dart) produces.
@DefaultAsset('package:pagurus_evm_chain/src/native.dart')
library;

import 'dart:ffi';

import 'package:ffi/ffi.dart';

/// Start with a JSON config; returns the bound port or -1 (then [evmnodeLastError]).
@Native<Int32 Function(Pointer<Utf8>)>(symbol: 'evmnode_start')
external int evmnodeStart(Pointer<Utf8> config);

@Native<Void Function()>(symbol: 'evmnode_stop')
external void evmnodeStop();

/// Listen again if the system took the socket; -1 on failure (then [evmnodeLastError]).
@Native<Int32 Function()>(symbol: 'evmnode_resume')
external int evmnodeResume();

/// One JSON-RPC request in-process; free the result with [evmnodeFree].
@Native<Pointer<Utf8> Function(Pointer<Utf8>)>(symbol: 'evmnode_request')
external Pointer<Utf8> evmnodeRequest(Pointer<Utf8> body);

@Native<Pointer<Utf8> Function()>(symbol: 'evmnode_last_error')
external Pointer<Utf8> evmnodeLastError();

@Native<Void Function(Pointer<Utf8>)>(symbol: 'evmnode_free')
external void evmnodeFree(Pointer<Utf8> s);

/// Takes ownership of a string the node returned.
String takeString(Pointer<Utf8> p) {
  final s = p.toDartString();
  evmnodeFree(p);
  return s;
}
