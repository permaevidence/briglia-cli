#!/usr/bin/env python3
"""Makes the TLS fixtures of `briglia __phone-transport-selftest` (phone channel
stage S4): a throwaway certificate authority and three server certificates for
the name relay.briglia.test, used only against a loopback socket inside the
selftest. Prints a Swift source file. The keys are made here, protect nothing
and are trusted by nothing outside that selftest.

Usage: python3 scripts/phone_tls_fixtures.py > TelegramConcierge/CLI/PhoneTransportSelftest+TLSFixtures.swift
Needs the `cryptography` package (a developer tool; CI does not run it).
"""
import datetime
from cryptography import x509
from cryptography.x509.oid import NameOID, ExtendedKeyUsageOID
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec


def name(common):
    return x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, common)])


def pem_key(key):
    return key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()).decode()


def pem_cert(cert):
    return cert.public_bytes(serialization.Encoding.PEM).decode()


UTC = datetime.timezone.utc
START = datetime.datetime(2026, 11, 1, tzinfo=UTC)
FAR = datetime.datetime(2126, 11, 1, tzinfo=UTC)

ca_key = ec.generate_private_key(ec.SECP256R1())
ca = (x509.CertificateBuilder().subject_name(name("Briglia selftest CA (trusted by nothing)"))
      .issuer_name(name("Briglia selftest CA (trusted by nothing)")).public_key(ca_key.public_key())
      .serial_number(x509.random_serial_number()).not_valid_before(START).not_valid_after(FAR)
      .add_extension(x509.BasicConstraints(ca=True, path_length=0), critical=True)
      .add_extension(x509.KeyUsage(False, False, False, False, False, True, True, False, False), critical=True)
      .sign(ca_key, hashes.SHA256()))


def leaf(host, start, end):
    key = ec.generate_private_key(ec.SECP256R1())
    cert = (x509.CertificateBuilder().subject_name(name(host)).issuer_name(ca.subject).public_key(key.public_key())
            .serial_number(x509.random_serial_number()).not_valid_before(start).not_valid_after(end)
            .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
            .add_extension(x509.SubjectAlternativeName([x509.DNSName(host)]), critical=False)
            .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
            .sign(ca_key, hashes.SHA256()))
    return pem_cert(cert), pem_key(key)


good = leaf("relay.briglia.test", START, FAR)
other = leaf("other.briglia.test", START, FAR)
expired = leaf("relay.briglia.test", datetime.datetime(2020, 1, 1, tzinfo=UTC), datetime.datetime(2020, 1, 2, tzinfo=UTC))


def swift(label, text):
    return f'    static let {label} = """\n' + "".join("    " + line + "\n" for line in text.strip().splitlines()) + '    """\n'


print("""// Made by scripts/phone_tls_fixtures.py. Do not edit by hand.
//
// TLS fixtures of `briglia __phone-transport-selftest` (phone channel stage
// S4): a throwaway certificate authority and three server certificates,
// used only against a loopback socket inside that selftest. The private
// keys below are test material made for this file: they protect nothing,
// and nothing outside the selftest trusts the authority (the transport's
// production path knows only the system trust store).
enum PhoneTransportTLSFixtures {
    static let serverName = "relay.briglia.test"
""")
print(swift("authority", pem_cert(ca)))
for label, (cert, key) in (("good", good), ("otherName", other), ("expired", expired)):
    print(swift(label + "Certificate", cert))
    print(swift(label + "Key", key))
print("}")
