import NetworkExtension

/// The network settings of VPN mode (docs/architecture.md, VPN mode), the same as VpnConfig.kt has for Android: only
/// 198.18.0.0/16 goes into the tunnel, and the DNS server is 198.18.0.1. iOS asks it for `.internal` names and for
/// `originDomains`, the hostnames in the services' origins, and for nothing else.
func makeSettings(originDomains: [String]) -> NEPacketTunnelNetworkSettings {
  let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
  let ipv4 = NEIPv4Settings(addresses: ["198.18.255.254"], subnetMasks: ["255.255.0.0"])
  ipv4.includedRoutes = [NEIPv4Route(destinationAddress: "198.18.0.0", subnetMask: "255.255.0.0")]
  settings.ipv4Settings = ipv4
  let dns = NEDNSSettings(servers: ["198.18.0.1"])
  dns.matchDomains = ["internal"] + originDomains
  // Not search domains too: a bare name such as "nas" must not become nas.internal.
  dns.matchDomainsNoSearch = true
  settings.dnsSettings = dns
  settings.mtu = Stack.mtu as NSNumber
  return settings
}
