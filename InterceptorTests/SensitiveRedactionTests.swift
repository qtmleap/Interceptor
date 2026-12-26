//
//  SensitiveRedactionTests.swift
//  InterceptorTests
//
//  Sensitive names in parameter rows and in displayed paths.
//

@testable import Interceptor
import XCTest

@MainActor
final class SensitiveRedactionTests: XCTestCase {
    func testExpandedSensitiveKeys() {
        for key in [
            "access_token", "X-Auth-Token", "code", "refresh_token", "ID_TOKEN", "session", "token", "auth", "cookie", "secret",
            "password", "key", "Authorization", "api-key", "apikey", "session_token_code", "X-CSRF-Token", "client_secret",
            "api_key", "Secret-Key", "session_id", "SessionID", "my_session", "x-app-session",
        ] {
            XCTAssertTrue(ParameterRow.isSensitive(key: key), key)
        }
        for key in ["monkey", "encode", "author", "keyword", "status_code", "page", "tokenizer", "sessions", "x-authorization-hint"] {
            XCTAssertFalse(ParameterRow.isSensitive(key: key), key)
        }
    }

    func testCamelCaseSecretsAreMaskedAndOrdinaryKeysAreNot() {
        for key in [
            "accessToken", "refreshToken", "idToken", "authToken", "apiKey", "APIKey", "sessionId", "SessionID", "clientSecret",
            "secretKey", "privateKey", "accessKey", "signingKey", "authKey", "X-Api-Key", "awsSecretAccessKey", "X-GameWebToken",
        ] {
            XCTAssertTrue(ParameterRow.isSensitive(key: key), key)
        }
        for key in ["sort_key", "sortKey", "primary_key", "primaryKey", "Sort-Key", "partition_key", "statusCode", "maxTokens", "keyName"] {
            XCTAssertFalse(ParameterRow.isSensitive(key: key), key)
        }
        XCTAssertEqual(SensitivePathRedactor.redact("/a?accessToken=x&sort_key=name"), "/a?accessToken=•••&sort_key=name")
    }

    func testRedactsOnlySensitiveQueryValues() {
        XCTAssertEqual(SensitivePathRedactor.redact("/cb?code=abc&page=1"), "/cb?code=•••&page=1")
        XCTAssertEqual(
            SensitivePathRedactor.redact("https://example.com/a?page=2&Access_Token=x%3Dy&token=a=b#top"),
            "https://example.com/a?page=2&Access_Token=•••&token=•••#top",
        )
        XCTAssertEqual(SensitivePathRedactor.redact("/a?access%5Ftoken=abc"), "/a?access%5Ftoken=•••")
    }

    func testEverythingElseIsUnchanged() {
        for path in ["/", "/api/token", "/a?", "/a?code", "/a?code=", "/a?q=%E3%81%82&&page=1&", "/a#code=abc", ""] {
            XCTAssertEqual(SensitivePathRedactor.redact(path), path)
        }
    }
}
