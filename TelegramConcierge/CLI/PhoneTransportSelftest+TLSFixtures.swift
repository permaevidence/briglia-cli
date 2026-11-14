// Made by scripts/phone_tls_fixtures.py. Do not edit by hand.
//
// TLS fixtures of `briglia __phone-transport-selftest` (phone channel stage
// S4): a throwaway certificate authority and three server certificates,
// used only against a loopback socket inside that selftest. The private
// keys below are test material made for this file: they protect nothing,
// and nothing outside the selftest trusts the authority (the transport's
// production path knows only the system trust store).
enum PhoneTransportTLSFixtures {
    static let serverName = "relay.briglia.test"

    static let authority = """
    -----BEGIN CERTIFICATE-----
    MIIBkTCCATagAwIBAgIUei6jR9ku1LRIMmmTE9US5lDAsaUwCgYIKoZIzj0EAwIw
    MzExMC8GA1UEAwwoQnJpZ2xpYSBzZWxmdGVzdCBDQSAodHJ1c3RlZCBieSBub3Ro
    aW5nKTAgFw0yNjExMDEwMDAwMDBaGA8yMTI2MTEwMTAwMDAwMFowMzExMC8GA1UE
    AwwoQnJpZ2xpYSBzZWxmdGVzdCBDQSAodHJ1c3RlZCBieSBub3RoaW5nKTBZMBMG
    ByqGSM49AgEGCCqGSM49AwEHA0IABGGVW7Cf3mCQ/swxYJqIjOvvOxXsXP6KZLnU
    hLqxHRxhCkQdjc4LOT8Ubm8OF7gLJ3r/Wl+c4qa95sEBS8TJ7DOjJjAkMBIGA1Ud
    EwEB/wQIMAYBAf8CAQAwDgYDVR0PAQH/BAQDAgEGMAoGCCqGSM49BAMCA0kAMEYC
    IQC+y4+RLbg3z5VWm+qOjAxJnxYdaYnlqK1Tlb1LVQ+3YAIhAI2XFx4TZngLp6dF
    kYyCF5eP4qOaaBogi6ZTmMhrdEKK
    -----END CERTIFICATE-----
    """

    static let goodCertificate = """
    -----BEGIN CERTIFICATE-----
    MIIBlzCCAT6gAwIBAgIUT2l6wWNfkGhwqshGYGsT7hQJlIAwCgYIKoZIzj0EAwIw
    MzExMC8GA1UEAwwoQnJpZ2xpYSBzZWxmdGVzdCBDQSAodHJ1c3RlZCBieSBub3Ro
    aW5nKTAgFw0yNjExMDEwMDAwMDBaGA8yMTI2MTEwMTAwMDAwMFowHTEbMBkGA1UE
    AwwScmVsYXkuYnJpZ2xpYS50ZXN0MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE
    hKZwrVJNilm7Y6nCjUOlXQait1M/hJFm+G+DC5zjeyvV5pVTOXjXDeVMWaLKWM7l
    E023GjS/kdKkve0x4l2686NEMEIwDAYDVR0TAQH/BAIwADAdBgNVHREEFjAUghJy
    ZWxheS5icmlnbGlhLnRlc3QwEwYDVR0lBAwwCgYIKwYBBQUHAwEwCgYIKoZIzj0E
    AwIDRwAwRAIgMUGgy6sMVLYv4VdEkZ2PDcBym3TwRVW/vUpo+xP89KUCIEZ0BwlL
    kOQ5hvb5hWKzEyJ2TRPXRR0rzpyPhRR1AB2w
    -----END CERTIFICATE-----
    """

    static let goodKey = """
    -----BEGIN PRIVATE KEY-----
    MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgXOthAG9q4mfuZ0RE
    hw5ogITGDHjqH8OTxmk9ZFWc5bGhRANCAASEpnCtUk2KWbtjqcKNQ6VdBqK3Uz+E
    kWb4b4MLnON7K9XmlVM5eNcN5UxZospYzuUTTbcaNL+R0qS97THiXbrz
    -----END PRIVATE KEY-----
    """

    static let otherNameCertificate = """
    -----BEGIN CERTIFICATE-----
    MIIBmTCCAT6gAwIBAgIUU6eUca3oE1sF3CYGUhGOKbXWM1UwCgYIKoZIzj0EAwIw
    MzExMC8GA1UEAwwoQnJpZ2xpYSBzZWxmdGVzdCBDQSAodHJ1c3RlZCBieSBub3Ro
    aW5nKTAgFw0yNjExMDEwMDAwMDBaGA8yMTI2MTEwMTAwMDAwMFowHTEbMBkGA1UE
    AwwSb3RoZXIuYnJpZ2xpYS50ZXN0MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE
    EvEDEyTTBJzqYFnZ45dVuuS3eGSGTCg7asvq/uVK1I2U/Y6gbA9dluDq+f62MmdI
    TKkpN8zkXuJw4XZ5xdTOr6NEMEIwDAYDVR0TAQH/BAIwADAdBgNVHREEFjAUghJv
    dGhlci5icmlnbGlhLnRlc3QwEwYDVR0lBAwwCgYIKwYBBQUHAwEwCgYIKoZIzj0E
    AwIDSQAwRgIhAK3YCyFl+j3sIq6679rB1cYOQps/qZYnM5/Kbmm08of7AiEA1hni
    NUXoQkEgF4agp3ENQpDe2orvAUslqY54BWePdd8=
    -----END CERTIFICATE-----
    """

    static let otherNameKey = """
    -----BEGIN PRIVATE KEY-----
    MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQg62lL2pkBNWQu37kS
    +v9+FBp7WsJ2qsclFUY5CuGsZlKhRANCAAQS8QMTJNMEnOpgWdnjl1W65Ld4ZIZM
    KDtqy+r+5UrUjZT9jqBsD12W4Or5/rYyZ0hMqSk3zORe4nDhdnnF1M6v
    -----END PRIVATE KEY-----
    """

    static let expiredCertificate = """
    -----BEGIN CERTIFICATE-----
    MIIBljCCATygAwIBAgIULTvDg4kqnWXO0ohqgpnP+FOOhJ0wCgYIKoZIzj0EAwIw
    MzExMC8GA1UEAwwoQnJpZ2xpYSBzZWxmdGVzdCBDQSAodHJ1c3RlZCBieSBub3Ro
    aW5nKTAeFw0yMDAxMDEwMDAwMDBaFw0yMDAxMDIwMDAwMDBaMB0xGzAZBgNVBAMM
    EnJlbGF5LmJyaWdsaWEudGVzdDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABASj
    KsbGaq4qhScudf1YQKBB2wTdr4wbY+w2cgJ90Yre/JVot/gYM1orEvk6cj1Yr24m
    j0w9wIcBiADBd90IPHqjRDBCMAwGA1UdEwEB/wQCMAAwHQYDVR0RBBYwFIIScmVs
    YXkuYnJpZ2xpYS50ZXN0MBMGA1UdJQQMMAoGCCsGAQUFBwMBMAoGCCqGSM49BAMC
    A0gAMEUCIQCS3OuAMWtkQZZXWJ7jl6s1jZl+PAcUxRSkWDp1onhVwQIgNcsEUdhD
    5KJZ7PjBZFiryE+6RDQP2hBij7A7e/OMXpo=
    -----END CERTIFICATE-----
    """

    static let expiredKey = """
    -----BEGIN PRIVATE KEY-----
    MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgFCd0eItyKN81atDQ
    Q5Zxg7s5sMULCo0Tk7QPk3ZgGWqhRANCAAQEoyrGxmquKoUnLnX9WECgQdsE3a+M
    G2PsNnICfdGK3vyVaLf4GDNaKxL5OnI9WK9uJo9MPcCHAYgAwXfdCDx6
    -----END PRIVATE KEY-----
    """

}
