import Foundation
import Testing

@testable import SealbreakCore
@testable import SealbreakInfrastructure

@Suite(
  .serialized,
  .enabled(
    if: IntegrationEnvironment.isConfigured,
    "Requires the ephemeral OpenBao or Vault instance created by the CI integration job."
  )
)
struct SealServerIntegrationTests {
  @Test
  func completesRealShamirUnsealFlowAndDetectsProduct() async throws {
    let environment = try IntegrationEnvironment()
    let profile = try ServerProfile(
      id: UUID(),
      name: "Integration Test",
      address: environment.serverURL
    )
    let client = SealServerClient(configuration: Self.makeClientConfiguration())

    let healthURL = try #require(URL(string: "\(environment.serverURL)/v1/sys/health"))
    let healthHTTPResponse = try await Self.firstHealthResponse(from: healthURL)
    #expect(healthHTTPResponse.statusCode == 503)

    let initialStatus = try await client.status(profile)
    #expect(initialStatus.initialized)
    #expect(initialStatus.sealed)
    #expect(initialStatus.type == "shamir")
    #expect(initialStatus.n == 3)
    #expect(initialStatus.t == 2)
    #expect(initialStatus.progress == 0)
    #expect(initialStatus.supportsUnseal)

    try await client.submit(
      ShareRecord(profile: profile, input: environment.firstShare)
    )

    let statusAfterFirstShare = try await client.status(profile)
    #expect(statusAfterFirstShare.sealed)
    #expect(statusAfterFirstShare.progress == 1)

    try await client.submit(
      ShareRecord(profile: profile, input: environment.secondShare)
    )

    let finalStatus = try await client.status(profile)
    #expect(finalStatus.initialized)
    #expect(!finalStatus.sealed)
    #expect(finalStatus.type == "shamir")
    #expect(finalStatus.progress == 0)

    let detectedProduct = try await client.detectProduct(profile)
    #expect(detectedProduct == environment.expectedProduct)
  }

  // A CI runner can stall the server for minutes without sending a byte. The
  // client limits below exceed the longest observed server stall with margin
  // and only bound how long a real failure takes. The product defaults in
  // `SealServerClient.makeConfiguration()` stay unchanged.
  private static let clientRequestTimeout: TimeInterval = 240
  private static let clientResourceTimeout: TimeInterval = 240
  // Never stricter than the single 60 s default request the test made before.
  private static let healthAttemptTimeout: TimeInterval = 60
  private static let healthWarmUpBudget: Duration = .seconds(180)
  private static let healthRetryDelay: Duration = .seconds(1)
  // A stalled server can drop a half-done TLS handshake, which surfaces as
  // `.secureConnectionFailed`, so that is retried. Certificate validation
  // failures (`.serverCertificateUntrusted` and the other -1201…-1206 codes)
  // are not in this set and fail at once.
  private static let retriedHealthErrors: Set<URLError.Code> = [
    .timedOut,
    .cannotConnectToHost,
    .networkConnectionLost,
    .secureConnectionFailed,
  ]

  /// The product configuration with longer timeouts; everything else, including
  /// TLS settings, stays as the product sets it.
  private static func makeClientConfiguration() -> URLSessionConfiguration {
    let configuration = SealServerClient.makeConfiguration()
    configuration.timeoutIntervalForRequest = clientRequestTimeout
    configuration.timeoutIntervalForResource = clientResourceTimeout
    return configuration
  }

  /// Polls the idempotent health endpoint until the server answers. Only
  /// timeouts and connection errors are retried; any HTTP answer, whatever its
  /// status, and every other error end the wait. The session has no delegate,
  /// so certificate validation uses the system default, as before.
  private static func firstHealthResponse(from url: URL) async throws -> HTTPURLResponse {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = healthAttemptTimeout
    configuration.timeoutIntervalForResource = healthAttemptTimeout
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }

    let deadline = ContinuousClock.now.advanced(by: healthWarmUpBudget)
    while true {
      do {
        let (_, response) = try await session.data(from: url)
        return try #require(response as? HTTPURLResponse)
      } catch let error as URLError where retriedHealthErrors.contains(error.code) {
        guard ContinuousClock.now < deadline else {
          throw error
        }
        try await Task.sleep(for: healthRetryDelay)
      }
    }
  }
}

private struct IntegrationEnvironment {
  private static let serverURLKey = "SEALBREAK_INTEGRATION_SERVER_URL"
  private static let serverProductKey = "SEALBREAK_INTEGRATION_SERVER_PRODUCT"
  private static let firstShareKey = "SEALBREAK_INTEGRATION_SHARE_1"
  private static let secondShareKey = "SEALBREAK_INTEGRATION_SHARE_2"

  static var isConfigured: Bool {
    let environment = ProcessInfo.processInfo.environment
    return [
      serverURLKey,
      serverProductKey,
      firstShareKey,
      secondShareKey,
    ].allSatisfy { key in
      guard let value = environment[key] else {
        return false
      }
      return !value.isEmpty
    }
  }

  let serverURL: String
  let expectedProduct: ServerProduct
  let firstShare: String
  let secondShare: String

  init(environment: [String: String] = ProcessInfo.processInfo.environment) throws {
    serverURL = try Self.requiredValue(for: Self.serverURLKey, in: environment)
    firstShare = try Self.requiredValue(for: Self.firstShareKey, in: environment)
    secondShare = try Self.requiredValue(for: Self.secondShareKey, in: environment)

    let product = try Self.requiredValue(for: Self.serverProductKey, in: environment)
    switch product {
    case "openbao":
      expectedProduct = .openBao
    case "vault":
      expectedProduct = .vault
    default:
      throw IntegrationEnvironmentError.unsupportedProduct(product)
    }
  }

  private static func requiredValue(
    for key: String,
    in environment: [String: String]
  ) throws -> String {
    guard let value = environment[key], !value.isEmpty else {
      throw IntegrationEnvironmentError.missingValue(key)
    }
    return value
  }
}

private enum IntegrationEnvironmentError: Error {
  case missingValue(String)
  case unsupportedProduct(String)
}
