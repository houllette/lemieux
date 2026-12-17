"""Loopback TLS termination for the optional SDK interoperability test."""

import asyncio
import base64
import ipaddress
import json
import ssl
import sys
import tempfile
from datetime import datetime, timedelta, timezone
from pathlib import Path

import grpc
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec


def identity():
    """Issue a fresh local certificate, valid only for this test listener."""
    now = datetime.now(timezone.utc)
    ca_key = ec.generate_private_key(ec.SECP256R1())
    leaf_key = ec.generate_private_key(ec.SECP256R1())
    issuer = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, "Fixture CA")])
    subject = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, "localhost")])
    builder = (x509.CertificateBuilder().issuer_name(issuer)
               .not_valid_before(now - timedelta(minutes=1))
               .not_valid_after(now + timedelta(hours=1)))
    issuer_id = x509.AuthorityKeyIdentifier.from_issuer_public_key(ca_key.public_key())
    ca_usage = x509.KeyUsage(digital_signature=True, content_commitment=False,
                             key_encipherment=False, data_encipherment=False, key_agreement=False,
                             key_cert_sign=True, crl_sign=True, encipher_only=None, decipher_only=None)
    ca = (builder.subject_name(issuer).serial_number(x509.random_serial_number())
          .public_key(ca_key.public_key())
          .add_extension(x509.SubjectKeyIdentifier.from_public_key(ca_key.public_key()), critical=False)
          .add_extension(issuer_id, critical=False)
          .add_extension(ca_usage, critical=True)
          .add_extension(x509.BasicConstraints(ca=True, path_length=0), critical=True)
          .sign(ca_key, hashes.SHA256()))
    names = [x509.IPAddress(ipaddress.ip_address("127.0.0.1")), x509.DNSName("localhost")]
    cert = (builder.subject_name(subject).serial_number(x509.random_serial_number())
            .public_key(leaf_key.public_key())
            .add_extension(x509.SubjectKeyIdentifier.from_public_key(leaf_key.public_key()), critical=False)
            .add_extension(issuer_id, critical=False)
            .add_extension(x509.ExtendedKeyUsage([x509.oid.ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
            .add_extension(x509.SubjectAlternativeName(names), critical=False)
            .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
            .sign(ca_key, hashes.SHA256()))
    key = leaf_key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                 serialization.NoEncryption())
    return ca.public_bytes(serialization.Encoding.DER), cert.public_bytes(serialization.Encoding.PEM), key


async def forward(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    except ConnectionError:
        pass
    finally:
        writer.close()


async def run(server, port):
    ca, cert, key = identity()
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_3
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp, "fixture.pem")
        path.write_bytes(key + cert)
        context.load_cert_chain(path)
    credentials = grpc.ssl_server_credentials(((key, cert),))
    rpc = server.add_secure_port("127.0.0.1:0", credentials)

    async def relay(reader, writer):
        incoming, outgoing = await asyncio.open_connection("127.0.0.1", port)
        await asyncio.gather(forward(reader, outgoing), forward(incoming, writer))

    listener = await asyncio.start_server(relay, "127.0.0.1", 0, ssl=context)
    server.start()
    try:
        async with listener:
            print(json.dumps({"grpc": rpc, "https": listener.sockets[0].getsockname()[1],
                              "ca": base64.b64encode(ca).decode("ascii")}), flush=True)
            await asyncio.to_thread(sys.stdin.readline)
    finally:
        server.stop(grace=0).wait()
