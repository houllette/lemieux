"""Offline interoperability check for the official a2a-sdk[grpc,signing].

Run through scripts/a2a_sdk_smoke.exs, with a scripted provider and disposable
in-memory keys. The Elixir host supplies loopback addresses for every binding.
"""

import asyncio
import base64
import json
import ssl
import sys
from importlib.metadata import version

import grpc
import httpx
from a2a import types
from a2a.client.transports.grpc import GrpcTransport
from a2a.client.transports.jsonrpc import JsonRpcTransport
from a2a.client.transports.rest import RestTransport
from a2a.utils.signing import create_agent_card_signer, create_signature_verifier
from cryptography.hazmat.primitives.asymmetric.ed25519 import (
    Ed25519PrivateKey,
    Ed25519PublicKey,
)
from google.protobuf.json_format import MessageToDict, ParseDict


def request(identifier):
    return ParseDict(
        {"message": {"messageId": identifier, "role": "ROLE_USER",
                     "parts": [{"text": "Answer a question"}]}},
        types.SendMessageRequest(),
    )


async def exercise(transport, binding, verify):
    extended = await transport.get_extended_agent_card(types.GetExtendedAgentCardRequest())
    verify(extended)
    assert extended.description == "Extended TCK agent"
    response = await transport.send_message(request("python-request-" + binding))
    assert response.WhichOneof("payload") == "task"
    assert response.task.status.state == types.TaskState.Value("TASK_STATE_COMPLETED")
    assert response.task.artifacts[0].parts[0].text == "Hello from TCK"
    retrieved = await transport.get_task(types.GetTaskRequest(id=response.task.id))
    assert retrieved.id == response.task.id
    listed = await transport.list_tasks(types.ListTasksRequest(context_id=retrieved.context_id))
    assert [task.id for task in listed.tasks] == [retrieved.id]

    frames = [frame async for frame in transport.send_message_streaming(
        request("python-stream-" + binding)
    )]
    assert frames[0].WhichOneof("payload") == "task"
    assert any(frame.WhichOneof("payload") == "artifact_update" for frame in frames)
    assert frames[-1].status_update.status.state == types.TaskState.Value("TASK_STATE_COMPLETED")

    waiting = await transport.send_message(request("tck-input-required-python-" + binding))
    task_id = waiting.task.id
    config = types.TaskPushNotificationConfig(
        task_id=task_id, id="config", url="https://example.com/tck-push-webhook"
    )
    saved = await transport.create_task_push_notification_config(config)
    assert saved == config
    assert await transport.get_task_push_notification_config(
        types.GetTaskPushNotificationConfigRequest(task_id=task_id, id="config")
    ) == config
    page = await transport.list_task_push_notification_configs(
        types.ListTaskPushNotificationConfigsRequest(task_id=task_id)
    )
    assert list(page.configs) == [config]
    await transport.delete_task_push_notification_config(
        types.DeleteTaskPushNotificationConfigRequest(task_id=task_id, id="config")
    )
    stream = transport.subscribe(types.SubscribeToTaskRequest(id=task_id))
    initial = await anext(stream)
    assert initial.task.status.state == types.TaskState.Value("TASK_STATE_INPUT_REQUIRED")
    canceled = await transport.cancel_task(types.CancelTaskRequest(id=task_id))
    assert canceled.status.state == types.TaskState.Value("TASK_STATE_CANCELED")
    updates = [frame async for frame in stream]
    assert updates[-1].status_update.status.state == canceled.status.state
    print(f"Python SDK passed all 11 operations over {binding}", file=sys.stderr)


async def main(url, encoded_public, encoded_ca):
    key = Ed25519PublicKey.from_public_bytes(base64.b64decode(encoded_public))

    def trusted_key(kid, jku):
        assert kid == "elixir" and jku is None
        return key

    verify = create_signature_verifier(trusted_key, ["EdDSA"])
    ca = ssl.DER_cert_to_PEM_cert(base64.b64decode(encoded_ca))
    context = ssl.create_default_context(cadata=ca)
    async with httpx.AsyncClient(timeout=10, headers={"A2A-Version": "1.0"},
                                 trust_env=False, verify=context) as http:
        card_json = (await http.get(url + "/.well-known/agent-card.json")).json()
        card = ParseDict(card_json, types.AgentCard(), ignore_unknown_fields=False)
        verify(card)
        addresses = {entry.protocol_binding: entry.url for entry in card.supported_interfaces}
        assert addresses["JSONRPC"] == url + "/rpc"
        assert addresses["HTTP+JSON"] == url + "/rest"
        assert addresses["GRPC"].startswith("https://127.0.0.1:")
        flow = card.security_schemes["auth"].oauth2_security_scheme.flows.client_credentials
        assert "tasks" in flow.scopes
        assert list(card.security_requirements[0].schemes["auth"].list) == ["tasks"]
        http.headers["Authorization"] = "Bearer fixture-owner"
        await exercise(JsonRpcTransport(http, card, addresses["JSONRPC"]), "JSONRPC", verify)
        await exercise(RestTransport(http, card, addresses["HTTP+JSON"]), "HTTP+JSON", verify)
        credentials = grpc.composite_channel_credentials(
            grpc.ssl_channel_credentials(root_certificates=ca.encode("ascii")),
            grpc.access_token_call_credentials("fixture-owner"),
        )
        async with grpc.aio.secure_channel(addresses["GRPC"].removeprefix("https://"), credentials) as channel:
            await exercise(GrpcTransport(channel, card), "GRPC", verify)
        failure = await http.post(url + "/rpc", json={"jsonrpc": "2.0", "id": "missing",
                                  "method": "GetTask", "params": {"id": "missing"}})
        assert failure.json()["error"]["code"] == -32001

    private = Ed25519PrivateKey.generate()
    card.ClearField("signatures")
    card.name = "Python – épreuve"
    sign = create_agent_card_signer(private, {"kid": "python", "alg": "EdDSA", "typ": "JOSE"})
    public = base64.b64encode(private.public_key().public_bytes_raw()).decode("ascii")
    print(json.dumps({"card": MessageToDict(sign(card)), "public": public,
                      "version": version("a2a-sdk")}))


asyncio.run(asyncio.wait_for(main(*sys.argv[1:]), timeout=60))
