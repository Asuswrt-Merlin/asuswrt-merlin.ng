<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Transitional//EN" "http://www.w3.org/TR/xhtml1/DTD/xhtml1-transitional.dtd">
<html xmlns="http://www.w3.org/1999/xhtml">
<head>
<meta http-equiv="X-UA-Compatible" content="IE=Edge">
<meta http-equiv="Content-Type" content="text/html; charset=utf-8">
<meta http-equiv="Pragma" content="no-cache">
<meta http-equiv="Expires" content="-1">
<link rel="shortcut icon" href="images/favicon.png">
<link rel="icon" href="images/favicon.png">
<title><#Web_Title#> - IPv6 Manager</title>
<link rel="stylesheet" type="text/css" href="index_style.css">
<link rel="stylesheet" type="text/css" href="form_style.css">
<style>
.i6-note { color:#FFCC00; }
.i6-dim { color:#9AA5A9; }
.i6-mono { font-family:Consolas, "Lucida Console", monospace; }
.i6-err { color:#FF8080; font-weight:bold; margin:8px 0; }
.i6-ok { color:#7BD88F; margin:8px 0; }
.i6-net { margin-top:12px; }
.i6-net thead td { font-size:13px; }
.i6-net thead a { float:right; color:#FFCC00; cursor:pointer; text-decoration:underline; font-weight:normal; }
.i6-net td span { margin-left:6px; }
</style>
<script type="text/javascript" src="/js/jquery.js"></script>
<script type="text/javascript" src="/state.js"></script>
<script type="text/javascript" src="/general.js"></script>
<script type="text/javascript" src="/popup.js"></script>
<script type="text/javascript" src="/help.js"></script>
<script type="text/javascript">
var custom_settings = <% get_custom_settings(); %>;
var st = null;		// last status from the router
var nets = [];		// what is being edited
var waiting = null;	// request number of the change being applied
var waited = 0;
var fresh = true;	// nothing has been put into the form yet
var action = "";	// what was asked for: "" is a change of settings

var MODES = [["mixed", "SLAAC + DHCPv6 (all devices)"], ["slaac", "SLAAC only"],
	["stateless", "SLAAC + stateless DHCPv6"], ["stateful", "DHCPv6 only (stateful)"], ["off", "Off"]];
var UPS = [["auto", "Automatic"], ["native", "Native public prefix"], ["npt", "NPT: 1:1 prefix translation"],
	["masq", "NAT66: share the router's address"], ["none", "Local only"]];
var DONE = { refresh:"", restart:"Applied again.", doctor:"Diagnostics finished.", reset:"Switched off and reset to the default settings." };
var STATE = { native:"Native", npt:"NPT", masq:"NAT66", none:"Local only", pending:"Not active", firmware:"Left to the firmware", missing:"Interface missing" };

function esc(s) { return $("<div>").text(s === null || s === undefined ? "" : String(s)).html().replace(/"/g, "&quot;"); }

function initial() {
	show_menu();
	document.form.current_page.value = document.form.next_page.value = location.pathname.substring(1);
	load(true);
}

function load(edit) {
	$.ajax({ url:"/user/ip6mgr/status.json", dataType:"json", cache:false, timeout:8000,
		success: function(d) {
			st = d;
			if (waiting !== null) {
				if (!d.result || d.result.req !== waiting) return again();
				var err = d.result.error;
				waiting = null;
				$("#applyBtn, .i6-act").prop("disabled", false);
				if (action === "" || err) message(err ? (action === "" ? "Not saved: " : "") + err : "Saved and applied.", !!err);
				else message(DONE[action] || "", false);
				if (action === "doctor" && !err) $("#report").text(d.result.report.join("\n")).show();
				edit = fresh || (!err && (action === "" || action === "reset"));
				action = "";
			}
			if (edit) startEdit();
			drawStatus();
			// While it is off nothing keeps the status up to date
			if (!d.enabled && !load.asked) run("refresh");
		},
		error: function() {
			if (waiting !== null) return again();
			run("refresh");		// nothing there yet: ask for it
		}
	});
}

function again() {
	if (++waited > 40) {
		waiting = null;
		$("#applyBtn, .i6-act").prop("disabled", false);
		if (st && fresh) { startEdit(); drawStatus(); }
		if (!st) message("The router did not send any status. Check that the JFFS partition is on under Administration > System.", true);
		else message("No answer from the router yet. Check the system log, then reload this page.", true);
		return;
	}
	setTimeout(function() { load(false); }, 2000);
}

function message(text, bad) {
	$("#msg").attr("class", bad ? "i6-err" : "i6-ok").text(text);
}

function startEdit() {
	fresh = false;
	nets = $.map(st.nets, function(n) {
		return { "if":n["if"], mode:n.mode, up:n.up, slot:n.slot, isolate:n.isolate, inbound:n.inbound, pd:n.pd, subnet:n.subnet };
	});
	$("input[name=i6_enabled][value=" + st.enabled + "]").prop("checked", true);
	$.each(st.settings, function(k, v) { $("#s_" + k).val(v); });
	drawNets();
}

/* ---- status ---- */
function drawStatus() {
	var len = st.pdlen, rows = "", leases = "";
	$("#v_prefix").html(st.pd ? '<span class="i6-mono">' + esc(st.pd) + "/" + len + "</span> " +
		(len < 64 ? "(" + Math.pow(2, 64 - len) + " networks of /64)" : "(a single /64: other networks need NPT or NAT66)") : "None received");
	$("#v_wan").text(st.wan || "No IPv6 connection");
	$("#v_caps").html("NPT: " + yes(st.caps.netmap) + " &nbsp; NAT66: " + yes(st.caps.masq) + " &nbsp; Prefix delegation: " + yes(st.caps.pdd));
	$("#fwWarn").toggle(st.fw !== "1");
	$("#removeBtn").toggle(!st.builtin);
	$("#svcWarn").toggle(st.service === "" || st.service === "disabled");
	$.each(st.nets, function(i, n) {
		var inside = n.inside ? n.inside + "/" + n.r_len : "-", out = "-";
		if (n.r_up === "native") out = "same";
		else if (n.r_up === "npt") out = n.outside + "/" + n.r_len;
		else if (n.r_up === "masq") out = "router's address";
		rows += "<tr><td>" + esc(n["if"]) + "</td><td>" + esc(STATE[n.r_up] || n.r_up) + (n.why ? '<br><span class="i6-note">' + esc(n.why) + "</span>" : "") +
			'</td><td class="i6-mono">' + esc(inside) + '</td><td class="i6-mono">' + esc(out) + "</td></tr>";
		$.each((n.leases && n.leases.leases) || [], function(j, l) {
			if (l.len === 128) return;
			leases += "<tr><td>" + esc(n["if"]) + '</td><td class="i6-mono">' + esc(l.prefix) + '</td><td class="i6-mono">' + esc(l.peer) +
				"</td><td>" + Math.max(0, Math.round((l.expires - st.time) / 60)) + " min</td></tr>";
		});
	});
	$("#statusRows").html(st.enabled ? rows : '<tr><td colspan="4">IPv6 Manager is switched off. The firmware\'s own settings are in use.</td></tr>');
	$("#leaseRows").html(leases);
	$("#leaseTable").toggle(!!st.enabled && leases !== "");
}
function yes(v) { return v ? "available" : '<span class="i6-dim">not on this router</span>'; }

/* ---- editor ---- */
function options(list, cur) {
	return $.map(list, function(o) {
		return '<option value="' + esc(o[0]) + '"' + (String(o[0]) === String(cur) ? " selected" : "") + ">" + esc(o[1]) + "</option>";
	}).join("");
}
function row(title, body, hint) {
	return "<tr><th>" + title + "</th><td>" + body + (hint ? '<span class="i6-dim">' + hint + "</span>" : "") + "</td></tr>";
}
function ifLabel(name) {
	var r = name;
	$.each(st.ifaces, function(i, f) {
		if (f["if"] === name) r = name + (name === st.lan ? " (main LAN" : f.sdn ? " (guest network" : " (bridge") + (f.v4 ? ", " + f.v4 : "") + ")";
	});
	return r;
}
function pdList(n) {
	var list = [["0", "Off"]], min = 56;
	if (n["if"] === st.lan && st.pdlen > min) min = st.pdlen;
	for (var l = min; l <= 63; l++) list.push([l, "/" + l + " block, " + (Math.pow(2, 64 - l) - 1) + " × /64 to hand out"]);
	return list;
}
function drawNets() {
	var html = "";
	$.each(nets, function(i, n) {
		var lan = n["if"] === st.lan, sel = 'class="input_option" data-n="' + i + '" data-k=';
		var id = function(k) { return ' id="n' + i + "_" + k + '"'; };
		html += '<table width="100%" border="1" align="center" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTable i6-net"><thead><tr><td colspan="2">' +
			esc(ifLabel(n["if"])) + (lan ? "" : '<a onclick="removeNet(' + i + ')">Remove</a>') + "</td></tr></thead>";
		html += row("Address assignment", "<select " + sel + '"mode"' + id("mode") + ">" + options(MODES, n.mode) + "</select>");
		if (n.mode !== "off") {
			html += row("Internet access", "<select " + sel + '"up"' + id("up") + ">" + options(UPS, n.up) + "</select>",
				n.up === "auto" && !lan ? "Native if a /64 is free, else NPT" : "");
			if (n.mode !== "slaac" && st.caps.pdd)
				html += row("Delegate prefixes to routers", "<select " + sel + '"pd"' + id("pd") + ">" + options(pdList(n), n.pd) + "</select>",
					"For routers connected to this network");
			if (!lan && (n.up === "auto" || n.up === "native" || n.up === "npt"))
				html += row("Public subnet ID", '<input type="text" maxlength="4" class="input_6_table" data-n="' + i + '" data-k="subnet"' + id("subnet") +
					' value="' + esc(n.subnet) + '" autocomplete="off">', st.pd && st.pdlen < 64 ? "Hexadecimal, 0-" + (Math.min(65536, Math.pow(2, 64 - st.pdlen)) - 1).toString(16) + ". Empty: automatic" : "Empty: automatic");
			if (!lan) html += row("Isolate from other networks", radio(i, "isolate", n.isolate), "Internet, DNS and DHCP only");
			if (!lan || n.up === "npt") html += row("Allow incoming connections", radio(i, "inbound", n.inbound), "Your IPv6 firewall rules still apply");
		}
		html += "</table>";
	});
	$("#nets").html(html);
	$("#nets [data-k]").on("change", function() {
		var n = nets[$(this).data("n")], k = $(this).data("k"), v = $(this).val();
		n[k] = (k === "pd" || k === "isolate" || k === "inbound") ? parseInt(v, 10) : $.trim(v).toLowerCase();
		if (k === "mode" && v === "slaac") n.pd = 0;
		if (k !== "subnet") drawNets();
	});
	var free = $.grep(st.ifaces, function(f) { return $.grep(nets, function(n) { return n["if"] === f["if"]; }).length === 0; });
	$("#addIf").html(options($.map(free, function(f) { return [[f["if"], ifLabel(f["if"])]]; }), ""));
	$("#addRow").toggle(free.length > 0);
}
function radio(i, k, v) {
	return $.map([[1, "Yes"], [0, "No"]], function(o) {
		return '<input type="radio" class="input" name="n' + i + "_" + k + '" data-n="' + i + '" data-k="' + k + '" value="' + o[0] + '"' + (v === o[0] ? " checked" : "") + ">" + o[1];
	}).join(" ");
}
function addNet() {
	var name = $("#addIf").val(), slot = 1;
	if (!name) return;
	if (name === st.lan) slot = 0;
	else while ($.grep(nets, function(n) { return n.slot === slot; }).length) slot++;
	nets.push({ "if":name, mode:"mixed", up:name === st.lan ? "native" : "auto", slot:slot, isolate:name === st.lan ? 0 : 1, inbound:0, pd:0, subnet:"" });
	drawNets();
}
function removeNet(i) { nets.splice(i, 1); drawNets(); }

/* ---- apply ---- */
function problem() {
	var bad = "", num = { RA_INTERVAL:[4, 1800], RA_LIFETIME:[0, 9000], LEASE_TIME:[120, 2592000] };
	$.each(num, function(k, r) {
		var v = $("#s_" + k).val();
		if (!bad && (!/^\d+$/.test(v) || +v < r[0] || +v > r[1])) bad = $("#s_" + k).closest("tr").find("th").text() + ": enter a number from " + r[0] + " to " + r[1] + ".";
	});
	$.each(["DHCP6_START", "DHCP6_END"], function(i, k) {
		if (!bad && !/^[0-9a-f]{1,4}$/i.test($("#s_" + k).val())) bad = "DHCPv6 pool: enter 1 to 4 hexadecimal digits.";
	});
	if (!bad && parseInt($("#s_DHCP6_END").val(), 16) < parseInt($("#s_DHCP6_START").val(), 16)) bad = "DHCPv6 pool: the end is before the start.";
	if (!bad && !/^(auto|[0-9a-f:]+\/48)$/i.test($("#s_INTERNAL_PREFIX").val())) bad = "Internal prefix: enter auto or a /48, such as fd12:3456:789a::/48.";
	$.each(nets, function(i, n) {
		if (!bad && n.subnet && !/^[0-9a-f]{1,4}$/.test(n.subnet)) bad = n["if"] + ": the subnet ID must be 1 to 4 hexadecimal digits.";
	});
	return bad;
}
/* Hands a request to the router. Same as submitting the form, but without the page reload. */
function send(body, what, text) {
	load.asked = true;
	action = what;
	waiting = String(new Date().getTime());
	waited = 0;
	custom_settings.ip6mgr_cfg = waiting + ";" + body;
	document.getElementById("amng_custom").value = JSON.stringify(custom_settings);
	delete custom_settings.ip6mgr_cfg;
	$("#applyBtn, .i6-act").prop("disabled", true);
	message(text, false);
	$.ajax({ url:"/start_apply.htm", type:"POST", data:$("#ruleForm").serialize(), dataType:"text",
		complete: function() { setTimeout(function() { load(false); }, 1500); } });
}
var ASK = { reset:"Switch IPv6 Manager off and delete its settings?", uninstall:"Remove IPv6 Manager and its settings from the router?" };
function run(what) {
	if (waiting !== null) return;
	if (ASK[what] && !confirm(ASK[what])) return;
	if (what !== "doctor") $("#report").hide();
	send("ACTION=" + what, what, what === "refresh" ? "Reading the status..." : "Working, this takes a few seconds...");
	if (what === "uninstall") { waiting = null; setTimeout(function() { location.href = "/Advanced_IPv6_Content.asp"; }, 15000); }
}
function applyRule() {
	var bad = problem(), v;
	if (bad) return message(bad, true);
	v = [ "ENABLED=" + $("input[name=i6_enabled]:checked").val()];
	$.each(["INTERNAL_PREFIX", "RA_INTERVAL", "RA_LIFETIME", "LEASE_TIME", "DHCP6_START", "DHCP6_END", "SKIP_ACCEL"], function(i, k) {
		v.push(k + "=" + $.trim($("#s_" + k).val()).toLowerCase());
	});
	$.each(nets, function(i, n) {
		v.push(["net", n["if"], n.mode, n.up, "slot=" + n.slot, "isolate=" + n.isolate, "inbound=" + n.inbound, "pd=" + n.pd]
			.concat(n.subnet ? ["subnet=" + n.subnet] : []).join(","));
	});
	v = v.join(";");
	if (v.length > 2850) return message("That is too much for one request. Remove a network.", true);
	send(v, "", "Applying, this takes a few seconds...");
}
</script>
</head>
<body onload="initial();" class="bg">
<div id="TopBanner"></div>
<div id="Loading" class="popup_bg"></div>
<iframe name="hidden_frame" id="hidden_frame" src="" width="0" height="0" frameborder="0"></iframe>
<form method="post" name="form" id="ruleForm" action="/start_apply.htm" target="hidden_frame">
<input type="hidden" name="current_page" value="Advanced_IPv6_Content.asp">
<input type="hidden" name="next_page" value="Advanced_IPv6_Content.asp">
<input type="hidden" name="group_id" value="">
<input type="hidden" name="modified" value="0">
<input type="hidden" name="action_mode" value="apply">
<input type="hidden" name="action_wait" value="0">
<input type="hidden" name="action_script" value="start_ip6mgr">
<input type="hidden" name="first_time" value="">
<input type="hidden" name="preferred_lang" id="preferred_lang" value="<% nvram_get("preferred_lang"); %>">
<input type="hidden" name="firmver" value="<% nvram_get("firmver"); %>">
<input type="hidden" name="amng_custom" id="amng_custom" value="">
</form>
<table class="content" align="center" cellpadding="0" cellspacing="0">
<tr>
<td width="17">&nbsp;</td>
<td valign="top" width="202"><div id="mainMenu"></div><div id="subMenu"></div></td>
<td valign="top">
<div id="tabMenu" class="submenuBlock"></div>
<table width="98%" border="0" align="left" cellpadding="0" cellspacing="0">
<tr><td align="left" valign="top">
<table width="760px" border="0" cellpadding="5" cellspacing="0" bordercolor="#6b8fa3" class="FormTitle" id="FormTitle">
<tbody><tr><td bgcolor="#4D595D" valign="top">
<div>&nbsp;</div>
<div class="formfonttitle">IPv6 - IPv6 Manager</div>
<div style="margin:10px 0 10px 5px;" class="splitLine"></div>
<div class="formfontdesc">Choose how each network gets its IPv6 addresses and how it reaches the internet. IPv6 itself is switched on in the IPv6 tab.</div>
<div id="svcWarn" class="i6-note" style="display:none;">IPv6 is off in the router. Choose a connection type in the IPv6 tab first.</div>
<div id="fwWarn" class="i6-note" style="display:none;">The IPv6 firewall is off, so devices on your main LAN can be reached from the internet. Switch it on under Firewall &gt; IPv6 Firewall.</div>

<table width="100%" border="1" align="center" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTable">
<thead><tr><td colspan="2">General</td></tr></thead>
<tr><th>Enable IPv6 Manager</th><td><input type="radio" name="i6_enabled" class="input" value="1">Yes <input type="radio" name="i6_enabled" class="input" value="0">No</td></tr>
<tr><th>IPv6 connection</th><td id="v_wan">Loading...</td></tr>
<tr><th>Prefix from the ISP</th><td id="v_prefix"></td></tr>
<tr><th>This router supports</th><td id="v_caps"></td></tr>
</table>

<table width="100%" border="1" align="center" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTable_table" style="margin-top:12px;">
<thead><tr><td colspan="4">Status</td></tr></thead>
<tr><th width="14%">Network</th><th width="34%">State</th><th width="26%">Inside prefix</th><th width="26%">Seen from the internet</th></tr>
<tbody id="statusRows"></tbody>
</table>

<table id="leaseTable" width="100%" border="1" align="center" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTable_table" style="margin-top:12px;display:none;">
<thead><tr><td colspan="4">Prefixes delegated to other routers</td></tr></thead>
<tr><th>Network</th><th>Prefix</th><th>Router</th><th>Time left</th></tr>
<tbody id="leaseRows"></tbody>
</table>

<div id="nets"></div>

<table id="addRow" width="100%" border="1" align="center" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTable i6-net" style="display:none;">
<tr><th>Add a network or VLAN</th><td><select id="addIf" class="input_option"></select> <input type="button" class="button_gen" onclick="addNet();" value="Add"></td></tr>
</table>

<table width="100%" border="1" align="center" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTable i6-net">
<thead><tr><td colspan="2">Advanced</td></tr></thead>
<tr><th>Internal prefix for NPT and NAT66</th><td><input type="text" maxlength="43" class="input_25_table" id="s_INTERNAL_PREFIX" autocomplete="off"><span class="i6-dim">auto, or your own /48</span></td></tr>
<tr><th>Router advertisement interval</th><td><input type="text" maxlength="4" class="input_6_table" id="s_RA_INTERVAL"><span class="i6-dim">seconds</span></td></tr>
<tr><th>Router lifetime</th><td><input type="text" maxlength="4" class="input_6_table" id="s_RA_LIFETIME"><span class="i6-dim">seconds</span></td></tr>
<tr><th>Lease time</th><td><input type="text" maxlength="7" class="input_6_table" id="s_LEASE_TIME"><span class="i6-dim">seconds</span></td></tr>
<tr><th>DHCPv6 pool</th><td>::<input type="text" maxlength="4" class="input_6_table" id="s_DHCP6_START"> to ::<input type="text" maxlength="4" class="input_6_table" id="s_DHCP6_END"><span class="i6-dim">hexadecimal</span></td></tr>
<tr><th>Bypass hardware acceleration</th><td><select id="s_SKIP_ACCEL" class="input_option"><option value="0">No</option><option value="1">Yes</option></select><span class="i6-dim">Try Yes if translated connections stall</span></td></tr>
</table>

<table width="100%" border="1" align="center" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTable i6-net">
<thead><tr><td colspan="2">Tools</td></tr></thead>
<tr><th>Actions</th><td>
<input type="button" class="button_gen i6-act" onclick="run('refresh');" value="Refresh">
<input type="button" class="button_gen i6-act" onclick="run('restart');" value="Restart">
<input type="button" class="button_gen i6-act" onclick="run('doctor');" value="Diagnostics">
<input type="button" class="button_gen i6-act" onclick="run('reset');" value="Reset">
<input type="button" class="button_gen i6-act" id="removeBtn" onclick="run('uninstall');" value="Remove" style="display:none;">
</td></tr>
</table>
<pre id="report" class="i6-mono" style="display:none;background-color:#2B373B;color:#FFFFFF;padding:8px;white-space:pre-wrap;"></pre>

<div id="msg"></div>
<div class="apply_gen"><input id="applyBtn" type="button" class="button_gen" onclick="applyRule();" value="<#CTL_apply#>"></div>
</td></tr></tbody>
</table>
</td></tr>
</table>
</td>
<td width="10" align="center" valign="top">&nbsp;</td>
</tr>
</table>
<div id="footer"></div>
</body>
</html>
