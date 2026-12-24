import NetworkExtension
import XCTest

final class TunnelSettingsTests: XCTestCase {
  private let settings = makeSettings(originDomains: ["photos.example", "jellyfin.example"])

  func testTheOnlyRouteIsTheServiceRange() {
    XCTAssertEqual(settings.ipv4Settings?.addresses, ["198.18.255.254"])
    XCTAssertEqual(settings.ipv4Settings?.subnetMasks, ["255.255.0.0"])
    let routes = settings.ipv4Settings?.includedRoutes ?? []
    XCTAssertEqual(routes.map(\.destinationAddress), ["198.18.0.0"])
    XCTAssertEqual(routes.map(\.destinationSubnetMask), ["255.255.0.0"])
  }

  func testNoIPv6AndNoDefaultRoute() {
    XCTAssertNil(settings.ipv6Settings)
    XCTAssertFalse(settings.ipv4Settings?.includedRoutes?.contains { $0.destinationAddress == "0.0.0.0" } ?? true)
  }

  func testOnlyInternalNamesAndOriginsAreAskedOfTheTunnel() {
    XCTAssertEqual(settings.dnsSettings?.servers, ["198.18.0.1"])
    XCTAssertEqual(settings.dnsSettings?.matchDomains, ["internal", "photos.example", "jellyfin.example"])
    XCTAssertEqual(settings.dnsSettings?.matchDomainsNoSearch, true)
  }
}
