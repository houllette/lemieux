"""Loopback gRPC listener for scripts/a2a_tck.exs.

grpcio owns HTTP/2. The Elixir fixture receives unmodified protobuf bytes and
A2A metadata and returns length-prefixed protobuf messages or Status details.
The kit's generated types are also used to independently check both directions.
"""

import base64
import functools
import http.client
import json
import os
import struct
import sys
from concurrent.futures import ThreadPoolExecutor
from urllib.parse import urlsplit

import grpc
from google.protobuf.message_factory import GetMessageClass
from google.rpc import status_pb2


def pytest_runtest_call(item):
    """Use a fresh fixture principal per case, identical across transports.

    The kit reuses a session ID prefix for *different* messages in independent
    cases. Within one case the production retry and collision rules still apply.
    Approve only the actual loopback receiver created by the kit.
    """
    control = urlsplit(os.environ["LMX_TCK_CONTROL"])
    receiver = item.funcargs.get("webhook_receiver")
    url = receiver.url(item.funcargs.get("webhook_host", "localhost")) if receiver else None
    connection = http.client.HTTPConnection("127.0.0.1", control.port, timeout=5)
    try:
        connection.request("POST", control.path, json.dumps({"hook": url}))
        assert connection.getresponse().status == 200
    finally:
        connection.close()


def serve(backend, method, request, context):
    headers = {name: value for name, value in context.invocation_metadata()
               if name in ("a2a-version", "a2a-extensions", "authorization")}
    connection = http.client.HTTPConnection("127.0.0.1", backend.port, timeout=60)
    try:
        GetMessageClass(method.input_type).FromString(request)
        connection.request("POST", "/grpc/" + method.name, request, headers)
        response = connection.getresponse()
        if response.status != 200:
            raw = base64.b64decode(json.load(response)["status"])
            status = status_pb2.Status.FromString(raw)
            context.set_trailing_metadata((("grpc-status-details-bin", raw),))
            code = next(c for c in grpc.StatusCode if c.value[0] == status.code)
            context.abort(code, status.message)
        extensions = response.getheader("a2a-extensions")
        if extensions:
            context.send_initial_metadata((("a2a-extensions", extensions),))
        while context.is_active():
            frame = response.read(5)
            if not frame:
                break
            compression, size = struct.unpack(">BI", frame)
            if compression or size > 2_000_000:
                context.abort(grpc.StatusCode.INTERNAL, "invalid frame")
            data = response.read(size)
            GetMessageClass(method.output_type).FromString(data)
            yield data
    finally:
        connection.close()


def unary(serve_one, request, context):
    result, = serve_one(request, context)
    return result


def main():
    backend = urlsplit(sys.argv[1])
    if sys.argv[2] == "sdk":
        from a2a.types import AgentCard
        descriptor = AgentCard.DESCRIPTOR.file
    else:
        sys.path.insert(0, sys.argv[2])
        from specification.generated.a2a_pb2 import DESCRIPTOR
        descriptor = DESCRIPTOR

    service = descriptor.services_by_name["A2AService"]
    methods = {}
    for method in service.methods:
        handler = functools.partial(serve, backend, method)
        if method.server_streaming:
            rpc = grpc.unary_stream_rpc_method_handler(handler)
        else:
            rpc = grpc.unary_unary_rpc_method_handler(functools.partial(unary, handler))
        methods[method.name] = rpc
    server = grpc.server(ThreadPoolExecutor(max_workers=16))
    server.add_generic_rpc_handlers((grpc.method_handlers_generic_handler(service.full_name, methods),))
    if sys.argv[2] == "sdk":
        import asyncio
        import a2a_tls
        asyncio.run(a2a_tls.run(server, backend.port))
        return
    port = server.add_insecure_port("127.0.0.1:0")
    server.start()
    print(port, flush=True)
    try:
        sys.stdin.readline()
    finally:
        server.stop(grace=0).wait()


if __name__ == "__main__":
    main()
