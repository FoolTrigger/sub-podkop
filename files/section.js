"use strict";
"require form";
"require baseclass";
"require ui";
"require fs";
"require tools.widgets as widgets";
"require view.podkop.main as main";

let cachedAutoHwidPromise = null;

function getAutoHwid() {
  if (!cachedAutoHwidPromise) {
    cachedAutoHwidPromise = fs
      .exec("/usr/bin/podkop", ["get_subscription_hwid"])
      .then((res) => JSON.parse(res.stdout) || "-")
      .catch(() => "-");
  }
  return cachedAutoHwidPromise;
}

function formatBytesShort(bytes) {
  const n = Number(bytes) || 0;
  if (n < 1000) return `${n} B`;
  const units = ["B", "KB", "MB", "GB", "TB"];
  const exp = Math.min(Math.floor(Math.log10(n) / 3), units.length - 1);
  return `${Number((n / Math.pow(1000, exp)).toPrecision(3))} ${units[exp]}`;
}

function formatSubscriptionStatus(info) {
  if (!info || !info.exists) {
    return _("Not downloaded yet (save and apply settings, then update)");
  }
  const parts = [];
  if (Number(info.node_count) > 0) {
    if (Number(info.total_nodes) > Number(info.node_count)) {
      parts.push(_("%d of %d nodes").format(info.node_count, info.total_nodes));
    } else {
      parts.push(_("%d nodes").format(info.node_count));
    }
  }
  if (Number(info.updated_at) > 0) {
    parts.push(_("updated %s").format(new Date(Number(info.updated_at) * 1000).toLocaleString()));
  }
  if (info.has_userinfo) {
    const used = (Number(info.upload) || 0) + (Number(info.download) || 0);
    const total = Number(info.total) || 0;
    if (total > 0) {
      parts.push(`${formatBytesShort(used)} / ${formatBytesShort(total)}`);
    } else if (used > 0) {
      parts.push(formatBytesShort(used));
    }
    let exp = Number(info.expire) || 0;
    if (exp > 1e12) exp = Math.floor(exp / 1000);
    if (exp > 0) {
      const expMs = exp * 1000;
      const daysLeft = Math.ceil((expMs - Date.now()) / 86400000);
      const dateStr = new Date(expMs).toLocaleDateString();
      if (daysLeft < 0) {
        parts.push(_("expired %s").format(dateStr));
      } else {
        parts.push(_("expires %s (%d d)").format(dateStr, daysLeft));
      }
    } else {
      parts.push(_("no expiration date"));
    }
  } else {
    parts.push(_("provider did not send traffic/expiration headers"));
  }
  return parts.join(" • ") || "-";
}

function buildNodesReportContent(data) {
  if (!data || (!data.exists && !data.running)) {
    return [E("span", { style: "opacity: 0.75;" }, _("Not checked yet. Click the button above to probe real exit IPs and countries"))];
  }
  const items = [];
  if (data.running) {
    items.push(
      E("div", { style: "margin-bottom: 6px; font-weight: 600;" },
        _("Checking nodes: %d of %d...").format(Number(data.checked) || 0, Number(data.total) || 0)
      )
    );
  } else if (data.error) {
    items.push(E("div", { style: "color: #d9534f; margin-bottom: 6px;" }, String(data.error)));
  } else {
    const sumParts = [];
    if (Number(data.checked_at) > 0) {
      sumParts.push(_("Checked %s").format(new Date(Number(data.checked_at) * 1000).toLocaleString()));
    }
    const mm = Number(data.mismatches) || 0;
    sumParts.push(mm > 0 ? _("%d country mismatches").format(mm) : _("all recognized countries match"));
    const shared = Array.isArray(data.shared_ips) ? data.shared_ips : [];
    if (shared.length > 0) {
      sumParts.push(_("%d shared exit IPs").format(shared.length));
    }
    items.push(E("div", { style: `margin-bottom: 6px; font-weight: 600; ${mm > 0 ? "color: #e67e22;" : "color: #2e9e5b;"}` }, sumParts.join(" • ")));
  }

  const nodes = Array.isArray(data.nodes) ? data.nodes : [];
  if (nodes.length > 0) {
    const rows = nodes.map((n) => {
      let matchText = "-";
      let matchStyle = "opacity: 0.7;";
      if (n.match === "match") {
        matchText = `✓ ${n.country_code}`;
        matchStyle = "color: #2e9e5b; font-weight: 600;";
      } else if (n.match === "mismatch") {
        matchText = `⚠ ${n.expected_cc} → ${n.country_code}`;
        matchStyle = "color: #e67e22; font-weight: 600;";
      } else if (n.match === "error") {
        matchText = _("No answer");
        matchStyle = "color: #d9534f;";
      } else if (n.country_code) {
        matchText = n.country_code;
      }
      const loc = [n.country_code, n.country, n.city, n.isp].filter(Boolean).join(" • ");
      return E("tr", { class: "tr" }, [
        E("td", { class: "td", style: "padding: 4px 8px;" }, n.name || n.tag || "-"),
        E("td", { class: "td", style: "padding: 4px 8px; font-family: monospace;" }, n.ip || "-"),
        E("td", { class: "td", style: "padding: 4px 8px;" }, loc || "-"),
        E("td", { class: "td", style: `padding: 4px 8px; ${matchStyle}` }, matchText),
      ]);
    });
    items.push(
      E("div", { style: "max-height: 260px; overflow-y: auto; border: 1px solid rgba(128,128,128,0.25); border-radius: 4px;" }, [
        E("table", { class: "table", style: "width: 100%; margin: 0; font-size: 0.9em;" }, [
          E("tr", { class: "tr table-titles" }, [
            E("th", { class: "th", style: "padding: 4px 8px;" }, _("Node")),
            E("th", { class: "th", style: "padding: 4px 8px;" }, _("Exit IP")),
            E("th", { class: "th", style: "padding: 4px 8px;" }, _("Country / City / ISP")),
            E("th", { class: "th", style: "padding: 4px 8px;" }, _("Country Match")),
          ]),
          ...rows,
        ]),
      ])
    );
  }
  return items;
}

function renderNodesReport(section_id, data) {
  return E("div", { id: `pdk-sub-nodes-${section_id}` }, buildNodesReportContent(data));
}

function createSectionContent(section, singBoxFeatures = []) {
  let o = section.option(
    form.ListValue,
    "connection_type",
    _("Connection Type"),
    _("Select between VPN and Proxy connection methods for traffic routing"),
  );
  o.value("proxy", "Proxy");
  o.value("vpn", "VPN");
  o.value("block", "Block");
  o.value("exclusion", "Exclusion");

  o = section.option(
    form.ListValue,
    "proxy_config_type",
    _("Configuration Type"),
    _("Select how to configure the proxy"),
  );
  o.value("url", _("Connection URL"));
  o.value("selector", _("Selector"));
  o.value("urltest", _("URLTest"));
  o.value("subscription", _("Subscription"));
  o.value("outbound", _("Outbound Config"));
  o.default = "url";
  o.depends("connection_type", "proxy");

  o = section.option(
    form.TextValue,
    "proxy_string",
    _("Proxy Configuration URL"),
    _("vless://, ss://, trojan://, socks4/5://, hy2/hysteria2:// links")
  );
  o.depends("proxy_config_type", "url");
  o.rows = 5;
  // Enable soft wrapping for multi-line proxy URLs (e.g., for URLTest proxy links)
  o.wrap = "soft";
  // Render as a textarea to allow multiple proxy URLs/configs
  o.textarea = true;
  o.rmempty = false;
  o.sectionDescriptions = new Map();
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateProxyUrl(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.TextValue,
    "outbound_json",
    _("Outbound Configuration"),
    _("Enter complete outbound configuration in JSON format"),
  );
  o.depends("proxy_config_type", "outbound");
  o.rows = 10;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateOutboundJson(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.DynamicList,
    "selector_proxy_links",
    _("Selector Proxy Links"),
    _("vless://, ss://, trojan://, socks4/5://, hy2/hysteria2:// links")
  );
  o.depends("proxy_config_type", "selector");
  o.rmempty = false;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateProxyUrl(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.DynamicList,
    "urltest_proxy_links",
    _("URLTest Proxy Links"),
    _("vless://, ss://, trojan://, socks4/5://, hy2/hysteria2:// links")
  );
  o.depends("proxy_config_type", "urltest");
  o.rmempty = false;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateProxyUrl(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.Value,
    "subscription_url",
    _("Subscription URL"),
    _("Link of the subscription provided by your VPN service. The fastest node is selected automatically (URLTest)")
  );
  o.depends("proxy_config_type", "subscription");
  o.rmempty = false;
  o.placeholder = "https://example.com/sub/token";
  o.validate = function (section_id, value) {
    if (!value || value.length === 0) {
      return _("Subscription URL must not be empty");
    }

    const validation = main.validateUrl(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.ListValue,
    "subscription_hwid_mode",
    _("Subscription HWID"),
    _("Device ID sent to the subscription server. Providers that limit the number of devices need it")
  );
  o.value("auto", _("Automatic (generated from this router)"));
  o.value("custom", _("Custom"));
  o.value("off", _("Do not send"));
  o.default = "auto";
  o.depends("proxy_config_type", "subscription");

  o = section.option(
    form.Value,
    "subscription_hwid",
    _("Custom HWID"),
    _("Any string that identifies this device, for example 3f2a9c4e7b1d4a60")
  );
  o.depends({
    proxy_config_type: "subscription",
    subscription_hwid_mode: "custom",
  });
  o.rmempty = false;
  o.validate = function (section_id, value) {
    if (!value || value.length === 0) {
      return _("HWID must not be empty");
    }

    if (!/^[A-Za-z0-9._-]{1,128}$/.test(value)) {
      return _("Only letters, digits and the characters . _ - are allowed (up to 128)");
    }

    return true;
  };

  o = section.option(
    form.DummyValue,
    "_subscription_auto_hwid",
    _("Automatic HWID"),
    _("The HWID this router sends when the automatic mode is selected")
  );
  o.depends({
    proxy_config_type: "subscription",
    subscription_hwid_mode: "auto",
  });
  // The value returned by load() is what the dummy value shows
  o.load = function () {
    return getAutoHwid();
  };

  const validateDeviceValue = function (section_id, value) {
    if (!value || value.length === 0) {
      return true;
    }

    if (!/^[A-Za-z0-9._() /+:,-]{1,64}$/.test(value)) {
      return _("Letters, digits, spaces and the characters . _ ( ) / + : , - are allowed (up to 64)");
    }

    return true;
  };

  o = section.option(
    form.Value,
    "subscription_device_os",
    _("Device OS"),
    _("Value of the x-device-os header sent with the subscription request, for example Android or iOS. Empty: OpenWrt")
  );
  o.depends({
    proxy_config_type: "subscription",
    subscription_hwid_mode: "auto",
  });
  o.depends({
    proxy_config_type: "subscription",
    subscription_hwid_mode: "custom",
  });
  o.placeholder = "Android";
  o.validate = validateDeviceValue;

  o = section.option(
    form.Value,
    "subscription_os_version",
    _("OS Version"),
    _("Value of the x-ver-os header, for example 14. Empty: the OpenWrt release")
  );
  o.depends({
    proxy_config_type: "subscription",
    subscription_hwid_mode: "auto",
  });
  o.depends({
    proxy_config_type: "subscription",
    subscription_hwid_mode: "custom",
  });
  o.placeholder = "14";
  o.validate = validateDeviceValue;

  o = section.option(
    form.Value,
    "subscription_device_model",
    _("Device Model"),
    _("Value of the x-device-model header, for example SM-S918B. Empty: the router model")
  );
  o.depends({
    proxy_config_type: "subscription",
    subscription_hwid_mode: "auto",
  });
  o.depends({
    proxy_config_type: "subscription",
    subscription_hwid_mode: "custom",
  });
  o.placeholder = "SM-S918B";
  o.validate = validateDeviceValue;

  o = section.option(
    form.Value,
    "subscription_user_agent",
    _("Subscription User-Agent"),
    _("Some providers return a different format depending on the client. Leave the default unless the provider says otherwise")
  );
  o.value("v2rayN/7.0", "v2rayN/7.0");
  o.value("Happ/2.7.0", "Happ/2.7.0");
  o.value("v2raytun/ios", "v2raytun/ios");
  o.default = "v2rayN/7.0";
  o.rmempty = false;
  o.depends("proxy_config_type", "subscription");
  o.validate = function (section_id, value) {
    if (!value || value.length === 0) {
      return true;
    }

    if (/["'\\\r\n]/.test(value)) {
      return _("The User-Agent contains invalid characters");
    }

    return true;
  };

  const validateNodeFilter = function (section_id, value) {
    if (!value || value.length === 0) {
      return true;
    }

    if (value.length > 300) {
      return _("The filter is too long (up to 300 characters)");
    }

    if (/[\r\n]/.test(value)) {
      return _("The filter must be a single line");
    }

    if (/^\||\|$/.test(value) || /\|\|/.test(value)) {
      return _("The filter contains an empty branch (|)");
    }

    if (/\(\?/.test(value) || /\\[dwsDWS]/.test(value)) {
      return _("Only POSIX ERE syntax is supported (no (?:...), \\d, \\w, \\s)");
    }

    try {
      new RegExp(value);
    } catch (e) {
      return _("Invalid regular expression");
    }

    return true;
  };

  o = section.option(
    form.Value,
    "subscription_include",
    _("Include Nodes Matching"),
    _("Keep only the nodes whose name matches this regular expression (case-insensitive). Example: VPN#|Poland. Leave empty to keep all nodes")
  );
  o.depends("proxy_config_type", "subscription");
  o.placeholder = "VPN#|Poland";
  o.validate = validateNodeFilter;

  o = section.option(
    form.Value,
    "subscription_exclude",
    _("Exclude Nodes Matching"),
    _("Drop the nodes whose name matches this regular expression. Applied after the include filter. Example: Russia|Moscow")
  );
  o.depends("proxy_config_type", "subscription");
  o.placeholder = "Russia|Moscow";
  o.validate = validateNodeFilter;

  o = section.option(
    form.ListValue,
    "subscription_update_interval",
    _("Subscription Update Interval"),
    _("How often the router downloads the subscription again. Podkop is reloaded only if the nodes changed")
  );
  o.value("1h", _("Every 1 hour"));
  o.value("3h", _("Every 3 hours"));
  o.value("12h", _("Every 12 hours"));
  o.value("1d", _("Every 1 day"));
  o.default = "12h";
  o.depends("proxy_config_type", "subscription");

  o = section.option(
    form.Value,
    "subscription_max_nodes",
    _("Max Nodes Limit"),
    _("Maximum number of nodes to keep after filtering (0 = unlimited). Useful on routers with limited RAM")
  );
  o.depends("proxy_config_type", "subscription");
  o.default = "0";
  o.placeholder = "0";
  o.validate = function (section_id, value) {
    if (!value || value.length === 0) {
      return true;
    }
    if (!/^[0-9]+$/.test(value) || Number(value) > 500) {
      return _("Must be a number in the range of 0 - 500");
    }
    return true;
  };

  o = section.option(
    form.DummyValue,
    "_subscription_status",
    _("Subscription Status"),
    _("Cached node count, last update time, and provider traffic/expiration info")
  );
  o.depends("proxy_config_type", "subscription");
  o.load = function (section_id) {
    return fs
      .exec("/usr/bin/podkop", ["get_subscription_info", section_id])
      .then((res) => formatSubscriptionStatus(JSON.parse(res.stdout)))
      .catch(() => "-");
  };

  o = section.option(
    form.Button,
    "_subscription_update_now",
    _("Manual Update"),
    _("Download the subscription right now using the currently saved settings")
  );
  o.depends("proxy_config_type", "subscription");
  o.inputtitle = _("Update Subscription Now");
  o.inputstyle = "apply";
  o.onclick = function (ev, section_id) {
    const btn = ev.currentTarget || ev.target;
    if (btn) btn.disabled = true;

    return fs
      .exec("/usr/bin/podkop", ["subscription_update", section_id])
      .then((res) => {
        if (res.code === 0) {
          ui.addNotification(null, E("p", {}, _("Subscription updated successfully")), "info");
        } else {
          ui.addNotification(
            null,
            E("p", {}, _("Failed to update subscription. Save & Apply settings first or check system logs")),
            "error"
          );
        }
        return fs
          .exec("/usr/bin/podkop", ["get_subscription_info", section_id])
          .then((infoRes) => {
            const statusText = formatSubscriptionStatus(JSON.parse(infoRes.stdout));
            const statusEl = document.querySelector(`[id$=".${section_id}._subscription_status"]`);
            if (statusEl) {
              statusEl.textContent = statusText;
            }
          })
          .catch(() => {});
      })
      .catch((err) => {
        ui.addNotification(null, E("p", {}, String(err || _("Update failed"))), "error");
      })
      .finally(() => {
        if (btn) btn.disabled = false;
      });
  };

  o = section.option(
    form.Button,
    "_subscription_check_nodes",
    _("Check Node IPs & Countries"),
    _("Probes each node to verify its real exit IP, country, and whether it matches the node name")
  );
  o.depends("proxy_config_type", "subscription");
  o.inputtitle = _("Check Node IPs & Countries");
  o.inputstyle = "action";
  o.onclick = function (ev, section_id) {
    const btn = ev.currentTarget || ev.target;
    if (btn) btn.disabled = true;

    const pollProgress = () => {
      fs.exec("/usr/bin/podkop", ["get_subscription_node_check", section_id])
        .then((res) => {
          const data = JSON.parse(res.stdout || "{}");
          const box = document.getElementById(`pdk-sub-nodes-${section_id}`);
          if (box) {
            box.replaceChildren(...buildNodesReportContent(data));
          }
          if (data.running) {
            setTimeout(pollProgress, 1500);
          } else {
            if (btn) btn.disabled = false;
            if (data.error) {
              ui.addNotification(null, E("p", {}, String(data.error)), "error");
            } else if (data.exists) {
              ui.addNotification(null, E("p", {}, _("Node IP & country check completed")), "info");
            }
          }
        })
        .catch(() => {
          if (btn) btn.disabled = false;
        });
    };

    return fs
      .exec("/usr/bin/podkop", ["start_subscription_node_check", section_id])
      .then((res) => {
        const resp = JSON.parse(res.stdout || "{}");
        if (res.code !== 0 || resp.error) {
          ui.addNotification(null, E("p", {}, resp.error || _("Failed to start node check")), "error");
          if (btn) btn.disabled = false;
          return;
        }
        setTimeout(pollProgress, 600);
      })
      .catch((err) => {
        ui.addNotification(null, E("p", {}, String(err || _("Failed to start node check"))), "error");
        if (btn) btn.disabled = false;
      });
  };

  o = section.option(
    form.DummyValue,
    "_subscription_nodes_report",
    _("Node Check Results")
  );
  o.depends("proxy_config_type", "subscription");
  o.load = function (section_id) {
    return fs
      .exec("/usr/bin/podkop", ["get_subscription_node_check", section_id])
      .then((res) => renderNodesReport(section_id, JSON.parse(res.stdout || "{}")))
      .catch(() => renderNodesReport(section_id, null));
  };

  if (singBoxFeatures.includes("urltest.fallbacks")) {
    o = section.option(
      form.DynamicList,
      "urltest_fallback_links",
      _("Fallback URLs"),
      _("Used in this order only while none of the URLTest proxy links responds")
    );
    o.depends("proxy_config_type", "urltest");
    o.depends("proxy_config_type", "subscription");
    o.validate = function (section_id, value) {
      // Optional
      if (!value || value.length === 0) {
        return true;
      }

      const validation = main.validateProxyUrl(value);

      if (validation.valid) {
        return true;
      }

      return validation.message;
    };
  }

  o = section.option(
    form.ListValue,
    "urltest_check_interval",
    _("URLTest Check Interval"),
    _("The interval between connectivity tests")
  );
  o.value("30s", _("Every 30 seconds"));
  o.value("1m", _("Every 1 minute"));
  o.value("3m", _("Every 3 minutes"));
  o.value("5m", _("Every 5 minutes"));
  o.default = "3m";
  o.depends("proxy_config_type", "urltest");
  o.depends("proxy_config_type", "subscription");

  o = section.option(
    form.Value,
    "urltest_tolerance",
    _("URLTest Tolerance"),
    _("The maximum difference in response times (ms) allowed when comparing servers")
  );
  o.default = "50";
  o.rmempty = false;
  o.depends("proxy_config_type", "urltest");
  o.depends("proxy_config_type", "subscription");
  o.validate = function (section_id, value) {
    if (!value || value.length === 0) {
      return true;
    }

    const parsed = parseFloat(value);

    if (/^[0-9]+$/.test(value) && !isNaN(parsed) && isFinite(parsed) && parsed >= 50 && parsed <= 1000) {
      return true;
    }

    return _('Must be a number in the range of 50 - 1000');
  };

  o = section.option(
    form.Value,
    "urltest_testing_url",
    _("URLTest Testing URL"),
    _("The URL used to test server connectivity")
  );
  o.value("https://www.gstatic.com/generate_204", "https://www.gstatic.com/generate_204 (Google)");
  o.value("https://cp.cloudflare.com/generate_204", "https://cp.cloudflare.com/generate_204 (Cloudflare)");
  o.value("https://captive.apple.com", "https://captive.apple.com (Apple)");
  o.value("https://connectivity-check.ubuntu.com", "https://connectivity-check.ubuntu.com (Ubuntu)")
  o.default = "https://www.gstatic.com/generate_204";
  o.rmempty = false;
  o.depends("proxy_config_type", "urltest");
  o.depends("proxy_config_type", "subscription");

  o.validate = function (section_id, value) {
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateUrl(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  if (singBoxFeatures.includes("urltest.download_url")) {
    o = section.option(
      form.ListValue,
      "urltest_download_check",
      _("Download Check"),
      _("Before switching to a server, 64 KiB is downloaded through it, so a server that freezes connections after about 16 KB is skipped")
    );
    o.value("default", _("Default"));
    o.value("off", _("Disabled"));
    o.value("custom", _("Custom URL"));
    o.default = "default";
    o.depends("proxy_config_type", "urltest");
    o.depends("proxy_config_type", "subscription");

    o = section.option(
      form.Value,
      "urltest_download_url",
      _("Download Check URL"),
      _("The URL must serve at least 64 KiB or announce a shorter length")
    );
    Object.entries(main.URLTEST_DOWNLOAD_URL_OPTIONS).forEach(([key, label]) => {
      o.value(key, _(label));
    });
    o.default = "https://speed.cloudflare.com/__down?bytes=65536";
    o.rmempty = false;
    o.depends({ proxy_config_type: "urltest", urltest_download_check: "custom" });
    o.depends({
      proxy_config_type: "subscription",
      urltest_download_check: "custom",
    });

    o.validate = function (section_id, value) {
      if (!value || value.length === 0) {
        return true;
      }

      const validation = main.validateUrl(value);

      if (validation.valid) {
        return true;
      }

      return validation.message;
    };
  }

  o = section.option(
    form.Flag,
    "enable_udp_over_tcp",
    _("UDP over TCP"),
    _("Applicable for SOCKS and Shadowsocks proxy"),
  );
  o.default = "0";
  o.depends("connection_type", "proxy");
  o.rmempty = false;

  o = section.option(
    widgets.DeviceSelect,
    "interface",
    _("Network Interface"),
    _("Select network interface for VPN connection"),
  );
  o.depends("connection_type", "vpn");
  o.noaliases = true;
  o.nobridges = false;
  o.noinactive = false;
  o.filter = function (section_id, value) {
    // Blocked interface names that should never be selectable
    const blockedInterfaces = [
      "br-lan",
      "eth0",
      "eth1",
      "wan",
      "phy0-ap0",
      "phy1-ap0",
      "pppoe-wan",
      "lan",
    ];

    // Reject immediately if the value matches any blocked interface
    if (blockedInterfaces.includes(value)) {
      return false;
    }

    // Try to find the device object with the given name
    const device = this.devices.find((dev) => dev.getName() === value);

    // If no device is found, allow the value
    if (!device) {
      return true;
    }

    // Get the device type (e.g., "wifi", "ethernet", etc.)
    const type = device.getType();

    // Reject wireless-related devices
    const isWireless =
      type === "wifi" || type === "wireless" || type.includes("wlan");

    return !isWireless;
  };

  o = section.option(
    form.Flag,
    "domain_resolver_enabled",
    _("Domain Resolver"),
    _("Enable built-in DNS resolver for domains handled by this section"),
  );
  o.default = "0";
  o.rmempty = false;
  o.depends("connection_type", "vpn");

  o = section.option(
    form.ListValue,
    "domain_resolver_dns_type",
    _("DNS Protocol Type"),
    _("Select the DNS protocol type for the domain resolver"),
  );
  o.value("doh", _("DNS over HTTPS (DoH)"));
  o.value("dot", _("DNS over TLS (DoT)"));
  o.value("udp", _("UDP (Unprotected DNS)"));
  o.default = "udp";
  o.rmempty = false;
  o.depends("domain_resolver_enabled", "1");

  o = section.option(
    form.Value,
    "domain_resolver_dns_server",
    _("DNS Server"),
    _("Select or enter DNS server address"),
  );
  Object.entries(main.DNS_SERVER_OPTIONS).forEach(([key, label]) => {
    o.value(key, _(label));
  });
  o.default = "8.8.8.8";
  o.rmempty = false;
  o.depends("domain_resolver_enabled", "1");
  o.validate = function (section_id, value) {
    const validation = main.validateDNS(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.DynamicList,
    "community_lists",
    _("Community Lists"),
    _("Select a predefined list for routing") +
      ' <a href="https://github.com/itdoginfo/allow-domains" target="_blank">github.com/itdoginfo/allow-domains</a>',
  );
  o.placeholder = "Service list";
  Object.entries(main.DOMAIN_LIST_OPTIONS).forEach(([key, label]) => {
    o.value(key, _(label));
  });
  o.rmempty = true;
  let lastValues = [];
  let isProcessing = false;

  o.onchange = function (ev, section_id, value) {
    if (isProcessing) return;
    isProcessing = true;

    try {
      const values = Array.isArray(value) ? value : [value];
      let newValues = [...values];
      let notifications = [];

      const selectedRegionalOptions = main.REGIONAL_OPTIONS.filter((opt) =>
        newValues.includes(opt),
      );

      if (selectedRegionalOptions.length > 1) {
        const lastSelected =
          selectedRegionalOptions[selectedRegionalOptions.length - 1];
        const removedRegions = selectedRegionalOptions.slice(0, -1);
        newValues = newValues.filter(
          (v) => v === lastSelected || !main.REGIONAL_OPTIONS.includes(v),
        );
        notifications.push(
          E("p", {}, [
            E("strong", {}, _("Regional options cannot be used together")),
            E("br"),
            _(
              "Warning: %s cannot be used together with %s. Previous selections have been removed.",
            ).format(removedRegions.join(", "), lastSelected),
          ]),
        );
      }

      if (newValues.includes("russia_inside")) {
        const removedServices = newValues.filter(
          (v) => !main.ALLOWED_WITH_RUSSIA_INSIDE.includes(v),
        );
        if (removedServices.length > 0) {
          newValues = newValues.filter((v) =>
            main.ALLOWED_WITH_RUSSIA_INSIDE.includes(v),
          );
          notifications.push(
            E("p", { class: "alert-message warning" }, [
              E("strong", {}, _("Russia inside restrictions")),
              E("br"),
              _(
                "Warning: Russia inside can only be used with %s. %s already in Russia inside and have been removed from selection.",
              ).format(
                main.ALLOWED_WITH_RUSSIA_INSIDE.map(
                  (key) => main.DOMAIN_LIST_OPTIONS[key],
                )
                  .filter((label) => label !== "Russia inside")
                  .join(", "),
                removedServices.join(", "),
              ),
            ]),
          );
        }
      }

      if (JSON.stringify(newValues.sort()) !== JSON.stringify(values.sort())) {
        this.getUIElement(section_id).setValue(newValues);
      }

      notifications.forEach((notification) =>
        ui.addNotification(null, notification),
      );
      lastValues = newValues;
    } catch (e) {
      console.error("Error in onchange handler:", e);
    } finally {
      isProcessing = false;
    }
  };

  o = section.option(
    form.ListValue,
    "user_domain_list_type",
    _("User Domain List Type"),
    _("Select the list type for adding custom domains"),
  );
  o.value("disabled", _("Disabled"));
  o.value("dynamic", _("Dynamic List"));
  o.value("text", _("Text List"));
  o.default = "disabled";
  o.rmempty = false;

  o = section.option(
    form.DynamicList,
    "user_domains",
    _("User Domains"),
    _(
      "Enter domain names without protocols, e.g. example.com or sub.example.com",
    ),
  );
  o.placeholder = "Domains list";
  o.depends("user_domain_list_type", "dynamic");
  o.rmempty = false;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateDomain(value, true);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.TextValue,
    "user_domains_text",
    _("User Domains List"),
    _(
      "Enter domain names separated by commas, spaces, or newlines. You can add comments using //",
    ),
  );
  o.placeholder =
    "example.com, sub.example.com\n// Social networks\ndomain.com test.com // personal domains";
  o.depends("user_domain_list_type", "text");
  o.rows = 8;
  o.rmempty = false;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const domains = main.parseValueList(value);

    if (!domains.length) {
      return _(
        "At least one valid domain must be specified. Comments-only content is not allowed.",
      );
    }

    const { valid, results } = main.bulkValidate(domains, (row) =>
      main.validateDomain(row, true),
    );

    if (!valid) {
      const errors = results
        .filter((validation) => !validation.valid) // Leave only failed validations
        .map((validation) => `${validation.value}: ${validation.message}`); // Collect validation errors

      return [_("Validation errors:"), ...errors].join("\n");
    }

    return true;
  };

  o = section.option(
    form.ListValue,
    "user_subnet_list_type",
    _("User Subnet List Type"),
    _("Select the list type for adding custom subnets"),
  );
  o.value("disabled", _("Disabled"));
  o.value("dynamic", _("Dynamic List"));
  o.value("text", _("Text List"));
  o.default = "disabled";
  o.rmempty = false;

  o = section.option(
    form.DynamicList,
    "user_subnets",
    _("User Subnets"),
    _(
      "Enter subnets in CIDR notation (e.g. 103.21.244.0/22) or single IP addresses",
    ),
  );
  o.placeholder = "IP or subnet";
  o.depends("user_subnet_list_type", "dynamic");
  o.rmempty = false;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateSubnet(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.TextValue,
    "user_subnets_text",
    _("User Subnets List"),
    _(
      "Enter subnets in CIDR notation or single IP addresses, separated by commas, spaces, or newlines. " +
        "You can add comments using //",
    ),
  );
  o.placeholder =
    "103.21.244.0/22\n// Google DNS\n8.8.8.8\n1.1.1.1/32, 9.9.9.9 // Cloudflare and Quad9";
  o.depends("user_subnet_list_type", "text");
  o.rows = 10;
  o.rmempty = false;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const subnets = main.parseValueList(value);

    if (!subnets.length) {
      return _(
        "At least one valid subnet or IP must be specified. Comments-only content is not allowed.",
      );
    }

    const { valid, results } = main.bulkValidate(subnets, main.validateSubnet);

    if (!valid) {
      const errors = results
        .filter((validation) => !validation.valid) // Leave only failed validations
        .map((validation) => `${validation.value}: ${validation.message}`); // Collect validation errors

      return [_("Validation errors:"), ...errors].join("\n");
    }

    return true;
  };

  o = section.option(
    form.DynamicList,
    "local_domain_lists",
    _("Local Domain Lists"),
    _("Specify the path to the list file located on the router filesystem"),
  );
  o.placeholder = "/path/file.lst";
  o.rmempty = true;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validatePath(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.DynamicList,
    "local_subnet_lists",
    _("Local Subnet Lists"),
    _("Specify the path to the list file located on the router filesystem"),
  );
  o.placeholder = "/path/file.lst";
  o.rmempty = true;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validatePath(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.DynamicList,
    "remote_domain_lists",
    _("Remote Domain Lists"),
    _("Specify remote URLs to download and use domain lists"),
  );
  o.placeholder = "https://example.com/domains.srs";
  o.rmempty = true;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateUrl(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.DynamicList,
    "remote_subnet_lists",
    _("Remote Subnet Lists"),
    _("Specify remote URLs to download and use subnet lists"),
  );
  o.placeholder = "https://example.com/subnets.srs";
  o.rmempty = true;
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateUrl(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.DynamicList,
    "fully_routed_ips",
    _("Fully Routed IPs"),
    _(
      "Specify local IP addresses or subnets whose traffic will always be routed through the configured route",
    ),
  );
  o.placeholder = "192.168.1.2 or 192.168.1.0/24";
  o.rmempty = true;
  o.depends("connection_type", "proxy");
  o.depends("connection_type", "vpn");
  o.validate = function (section_id, value) {
    // Optional
    if (!value || value.length === 0) {
      return true;
    }

    const validation = main.validateSubnet(value);

    if (validation.valid) {
      return true;
    }

    return validation.message;
  };

  o = section.option(
    form.Flag,
    "mixed_proxy_enabled",
    _("Enable Mixed Proxy"),
    _(
      "Enable the mixed proxy, allowing this section to route traffic through both HTTP and SOCKS proxies",
    ),
  );
  o.default = "0";
  o.rmempty = false;
  o.depends("connection_type", "proxy");
  o.depends("connection_type", "vpn");

  o = section.option(
    form.Value,
    "mixed_proxy_port",
    _("Mixed Proxy Port"),
    _(
      "Specify the port number on which the mixed proxy will run for this section. " +
        "Make sure the selected port is not used by another service",
    ),
  );
  o.rmempty = false;
  o.depends("mixed_proxy_enabled", "1");

  o = section.option(
    form.Flag,
    "resolve_real_ip_for_routing",
    _("Resolve real IP for routing"),
    _("Enable DNS resolve to get real IP when routing"),
  );
  o.default = "1";
  o.rmempty = false;
  o.depends("connection_type", "proxy");
  o.depends("connection_type", "vpn");
}

const EntryPoint = {
  createSectionContent,
};

return baseclass.extend(EntryPoint);
