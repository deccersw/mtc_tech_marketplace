resource "yandex_vpc_network" "market" {
  name = local.name
}

resource "yandex_vpc_gateway" "nat" {
  name = "${local.name}-nat"
  shared_egress_gateway {}
}

resource "yandex_vpc_route_table" "outbound" {
  name       = "${local.name}-outbound"
  network_id = yandex_vpc_network.market.id
  static_route {
    destination_prefix = "0.0.0.0/0"
    gateway_id         = yandex_vpc_gateway.nat.id
  }
}

resource "yandex_vpc_subnet" "zone" {
  for_each       = var.subnets
  name           = "${local.name}-${each.key}"
  network_id     = yandex_vpc_network.market.id
  zone           = each.key
  v4_cidr_blocks = [each.value]
  route_table_id = yandex_vpc_route_table.outbound.id
}

resource "yandex_vpc_address" "entrypoint" {
  name = "${local.name}-ingress"
  external_ipv4_address {
    zone_id = local.zones[0]
  }
}

resource "yandex_vpc_security_group" "cluster" {
  name       = "${local.name}-cluster"
  network_id = yandex_vpc_network.market.id
  ingress {
    protocol          = "ANY"
    predefined_target = "self_security_group"
    from_port         = 0
    to_port           = 65535
  }
  ingress {
    protocol       = "ANY"
    v4_cidr_blocks = [local.pod_range, local.svc_range]
    from_port      = 0
    to_port        = 65535
  }
  ingress {
    protocol          = "TCP"
    predefined_target = "loadbalancer_healthchecks"
    from_port         = 0
    to_port           = 65535
  }
  ingress {
    description    = "HTTPS NodePort for istio-ingressgateway"
    protocol       = "TCP"
    port           = 30443
    v4_cidr_blocks = ["0.0.0.0/0"]
  }
  ingress {
    protocol       = "ICMP"
    v4_cidr_blocks = ["10.0.0.0/8", "192.168.0.0/16", "172.16.0.0/12"]
  }
  egress {
    protocol       = "ANY"
    from_port      = 0
    to_port        = 65535
    v4_cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "yandex_vpc_security_group" "store" {
  for_each   = { postgres = 6432, valkey = 6380 }
  name       = "${local.name}-${each.key}"
  network_id = yandex_vpc_network.market.id
  ingress {
    protocol       = "TCP"
    port           = each.value
    v4_cidr_blocks = concat(values(var.subnets), [local.pod_range])
  }
  ingress {
    protocol          = "ANY"
    predefined_target = "self_security_group"
    from_port         = 0
    to_port           = 65535
  }
  egress {
    protocol       = "ANY"
    v4_cidr_blocks = ["0.0.0.0/0"]
    from_port      = 0
    to_port        = 65535
  }
}
