/*
 * Kapra Cloud: connects the Kapra Silai app to the free Supabase backend
 * (see supabase/migrations/001_kapra_backend.sql and SUPABASE_SETUP.md).
 *
 * - Phone + password accounts (no paid SMS): the phone is turned into a
 *   private login email like p923001234567@users.kaprasilai.pk
 * - Orders, tailors, chat and reviews are saved on the server and shared
 *   across devices. Matching, commission and automation run on the server.
 * - "My Account" panel: customer orders + delivery code, tailor inbox
 *   (accept / decline / next stage / deliver with code), monthly earnings,
 *   commission payment, open-a-shop form, and an admin money summary.
 *
 * When no Supabase URL/key is set, this file does nothing and the app keeps
 * working offline with its demo data.
 */
(function () {
  'use strict';

  // Fill these two after creating the Supabase project (Settings -> API).
  // They are public values (the anon key is meant to be in the app).
  var SUPABASE_URL = '';
  var SUPABASE_ANON_KEY = '';

  var SUPABASE_JS = 'https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2';
  var PHONE_EMAIL_DOMAIN = 'users.kaprasilai.pk';
  var STAGES = ['Pickup Assigned', 'Fabric Picked Up', 'Cutting & Naap', 'Stitching', 'QC & Pressing', 'Out for Delivery', 'Delivered'];

  var sb = null;
  var state = {
    user: null, profile: null, myTailor: null, orders: [], secrets: {}, notifications: [],
    tailors: [], earnings: null, admin: null, pendingPayments: [], payoutsDue: [], disputes: [], flagged: [],
    settings: {}, channel: null, panelTab: 'orders', pendingOrder: null
  };

  // ---------------------------------------------------------------------------
  // Config + library loading
  // ---------------------------------------------------------------------------
  function readConfig() {
    var url = SUPABASE_URL, key = SUPABASE_ANON_KEY;
    try {
      var lu = localStorage.getItem('KAPRA_CLOUD_URL') || '';
      var lk = localStorage.getItem('KAPRA_CLOUD_KEY') || '';
      if (lu.indexOf('supabase.co') !== -1 && lk) { url = lu; key = lk; }
    } catch (e) {}
    url = (url || '').replace(/\/(rest|auth)\/v1\/?$/, '').replace(/\/$/, '');
    return { url: url, key: key };
  }

  function loadScript(src) {
    return new Promise(function (resolve, reject) {
      var s = document.createElement('script');
      s.src = src; s.async = true; s.onload = resolve; s.onerror = reject;
      document.head.appendChild(s);
    });
  }

  function enabled() { return !!sb; }

  // ---------------------------------------------------------------------------
  // Small helpers
  // ---------------------------------------------------------------------------
  function esc(s) {
    return String(s == null ? '' : s).replace(/[&<>"']/g, function (c) {
      return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
    });
  }
  function pkr(n) { return 'PKR ' + Number(n || 0).toLocaleString(); }
  function toast(title, msg, type) {
    if (typeof window.showToast === 'function') window.showToast(title, msg || '', type || 'success');
    else console.log('[KapraCloud]', title, msg);
  }
  function errMsg(e) { return (e && (e.message || e.error_description || e.msg)) || String(e); }
  function rerender() { try { if (typeof window.renderApp === 'function') window.renderApp(); } catch (e) { console.warn(e); } renderPanel(); }
  function getDb() { try { return db; } catch (e) { return null; } }        // eslint-disable-line no-undef
  function getApp() { try { return appState; } catch (e) { return null; } } // eslint-disable-line no-undef
  function persist() { try { if (typeof window.saveDatabase === 'function') window.saveDatabase(); } catch (e) {} }

  function phoneDigits(phone) {
    var d = String(phone || '').replace(/[^0-9]/g, '');
    if (d.indexOf('0092') === 0) d = d.slice(2);
    if (d.charAt(0) === '0') d = '92' + d.slice(1);
    if (d.length === 10 && d.charAt(0) === '3') d = '92' + d;
    return d;
  }
  function savedRef() {
    try {
      var m = location.search.match(/[?&]ref=([A-Za-z0-9]+)/);
      if (m) localStorage.setItem('KAPRA_REF', m[1].toUpperCase());
      return localStorage.getItem('KAPRA_REF') || '';
    } catch (e) { return ''; }
  }
  function phoneToEmail(phone) { return 'p' + phoneDigits(phone) + '@' + PHONE_EMAIL_DOMAIN; }
  function waLink(num, text) {
    var d = phoneDigits(num);
    return d ? 'https://wa.me/' + d + (text ? '?text=' + encodeURIComponent(text) : '') : '';
  }

  async function rpc(name, args) {
    var res = await sb.rpc(name, args || {});
    if (res.error) throw res.error;
    return res.data;
  }

  // ---------------------------------------------------------------------------
  // Mapping server rows -> the app's existing object shapes
  // ---------------------------------------------------------------------------
  function toAppTailor(t) {
    var d = t.data || {};
    var name = t.name || 'Tailor';
    return Object.assign({
      area: t.area || t.city, shopAddress: t.area || t.city,
      specialty: (t.category === 'Women' ? 'Ladies' : t.category === 'Both' ? 'Gents & Ladies' : 'Gents') + ' Custom Stitching',
      avatarBg: t.women_empowerment ? 'bg-rose-700' : 'bg-emerald-800',
      initials: name.split(' ').slice(0, 2).map(function (w) { return w[0] || ''; }).join('').toUpperCase(),
      badges: ['Verified Partner', t.area || t.city],
      customerReviews: [], subscriptionPlan: t.women_empowerment ? 'Women Empowerment Partner' : 'Standard Commission'
    }, d, {
      id: t.id, name: name, shopTitle: d.shopTitle || name, city: t.city, category: t.category === 'Both' ? 'Men' : t.category,
      phone: t.phone || '', whatsapp: t.whatsapp || '', basePrice: Number(t.base_price), expressFee: Number(t.express_fee),
      turnaroundDays: t.turnaround_days, womenEmpowerment: !!t.women_empowerment, verified: true,
      rating: Number(t.rating) || 5, reviewsCount: t.reviews_count, completedOrders: t.completed_orders,
      available: t.available, cloud: true
    });
  }

  function toAppOrder(o, chats) {
    var d = o.data || {};
    var t = state.tailors.find(function (x) { return x.id === o.tailor_id; });
    return Object.assign({}, d, {
      id: o.id, cloud: true, state: o.state,
      tailorId: o.tailor_id || '', tailorName: t ? t.name : (o.state === 'cancelled' ? 'Cancelled' : 'Finding a tailor…'),
      tailorWhatsapp: t ? (t.whatsapp || t.phone) : '',
      city: o.city, garmentType: o.garment_type || d.garmentType || 'Stitching',
      expressDelivery: o.express, paymentMethod: o.payment_method,
      totalPrice: Number(o.total_price), creditUsed: Number(o.credit_used),
      platformCommission: Number(o.platform_commission), tailorPayout: Number(o.tailor_payout),
      statusIndex: o.status_index, otpCode: state.secrets[o.id] || '',
      createdAt: new Date(o.created_at).toLocaleString(), deadline: o.deadline, acceptBy: o.accept_by,
      reviewed: o.reviewed, riderName: d.riderName || 'Tailor pickup', riderId: d.riderId || '',
      customization: d.customization || {},
      chatMessages: (chats[o.id] || []).map(function (m) {
        return { sender: m.sender_role === 'system' ? 'tailor' : m.sender_role, name: m.sender_name || '', text: m.body,
                 time: new Date(m.created_at).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' }) };
      })
    });
  }

  // ---------------------------------------------------------------------------
  // Loading data
  // ---------------------------------------------------------------------------
  async function loadSettings() {
    var res = await sb.from('app_settings').select('key,value,text_value');
    (res.data || []).forEach(function (r) { state.settings[r.key] = r.text_value != null && r.text_value !== '' ? r.text_value : Number(r.value); });
  }

  async function loadTailors() {
    var res = await sb.from('public_tailors').select('*').order('rating', { ascending: false });
    if (res.error) throw res.error;
    state.tailors = res.data || [];
    var D = getDb();
    if (D && state.tailors.length > 0) D.tailors = state.tailors.map(toAppTailor);
  }

  async function loadMine() {
    if (!state.user) return;
    var p = await sb.from('profiles').select('*').eq('id', state.user.id).maybeSingle();
    state.profile = p.data || null;
    var t = await sb.from('tailors').select('*').eq('owner_id', state.user.id).maybeSingle();
    state.myTailor = t.data || null;

    var o = await sb.from('orders').select('*').order('created_at', { ascending: false }).limit(200);
    if (o.error) throw o.error;
    state.orders = o.data || [];
    var s = await sb.from('order_secrets').select('*');
    state.secrets = {};
    (s.data || []).forEach(function (r) { state.secrets[r.order_id] = r.otp_code; });

    var ids = state.orders.map(function (x) { return x.id; });
    var chats = {};
    if (ids.length) {
      var c = await sb.from('chat_messages').select('*').in('order_id', ids.slice(0, 100)).order('created_at');
      (c.data || []).forEach(function (m) { (chats[m.order_id] = chats[m.order_id] || []).push(m); });
    }
    var n = await sb.from('notifications').select('*').order('created_at', { ascending: false }).limit(30);
    state.notifications = n.data || [];

    state.earnings = null; state.admin = null;
    if (state.myTailor) { try { state.earnings = await rpc('my_earnings', {}); } catch (e) {} }
    if (state.profile && state.profile.role === 'admin') {
      try {
        state.admin = await rpc('admin_summary', {});
        var pp = await sb.from('commission_payments').select('*').eq('status', 'pending').order('created_at');
        state.pendingPayments = pp.data || [];
        state.payoutsDue = await rpc('admin_payout_list', {}) || [];
        var ds = await sb.from('orders').select('id,tailor_id,total_price,dispute,payout_released').not('dispute', 'is', null).eq('payout_released', false);
        state.disputes = ds.data || [];
        var fl = await sb.from('tailors').select('id,name,city,pause_reason,rating,late_count,whatsapp').eq('flagged', true);
        state.flagged = fl.data || [];
      } catch (e) { console.warn(e); }
    }

    // Feed the existing screens
    var D = getDb(), A = getApp();
    if (D) {
      if (state.orders.length > 0) {
        D.orders = state.orders.map(function (x) { return toAppOrder(x, chats); });
        if (A && !D.orders.some(function (x) { return x.id === A.activeOrderId; })) A.activeOrderId = D.orders[0].id;
      }
      if (state.profile && D.currentUser) {
        D.currentUser.id = state.profile.id;
        D.currentUser.name = state.profile.name || D.currentUser.name;
        D.currentUser.phone = state.profile.phone || D.currentUser.phone;
        D.currentUser.city = state.profile.city || D.currentUser.city;
        D.currentUser.address = state.profile.address || D.currentUser.address;
        D.currentUser.walletBalance = Number(state.profile.credit || 0);
        if (state.myTailor) D.currentUser.activeTailorId = state.myTailor.id;
      }
      persist();
    }
    if (A) { A.isLoggedIn = true; A.backendConnected = true; A.activeBackendOrigin = 'Supabase'; }
  }

  var refreshTimer = null;
  function refreshSoon() {
    clearTimeout(refreshTimer);
    refreshTimer = setTimeout(function () {
      Promise.resolve().then(loadTailors).then(loadMine).then(rerender).catch(function (e) { console.warn('[KapraCloud] refresh', e); });
    }, 300);
  }

  function subscribeLive() {
    if (state.channel) { try { sb.removeChannel(state.channel); } catch (e) {} }
    if (!state.user) return;
    state.channel = sb.channel('kapra-' + state.user.id)
      .on('postgres_changes', { event: 'INSERT', schema: 'public', table: 'notifications', filter: 'user_id=eq.' + state.user.id }, function (p) {
        var n = p.new || {};
        toast(n.title || 'Update', n.body || '', n.kind === 'late' || n.kind === 'paused' ? 'warning' : 'success');
        try { if (navigator.vibrate) navigator.vibrate(n.kind === 'new_order' ? [300, 150, 300] : 150); } catch (e) {}
        refreshSoon();
      })
      .on('postgres_changes', { event: '*', schema: 'public', table: 'orders' }, refreshSoon)
      .on('postgres_changes', { event: 'INSERT', schema: 'public', table: 'chat_messages' }, refreshSoon)
      .subscribe();
  }

  // ---------------------------------------------------------------------------
  // Hooks called from index.html
  // ---------------------------------------------------------------------------
  async function bootstrap(forceToast) {
    try {
      await loadSettings().catch(function () {});
      await loadTailors();
      if (state.user) { await loadMine(); subscribeLive(); }
      rerender();
      if (forceToast) toast('Live Backend Connected', 'Synchronized with Kapra Cloud', 'success');
      return true;
    } catch (e) {
      console.warn('[KapraCloud] bootstrap', e);
      return false;
    }
  }

  async function handleAuth() {
    var A = getApp(), D = getDb();
    var val = function (id) { var el = document.getElementById(id); return el ? String(el.value || '').trim() : ''; };
    var phone = val('authPhoneInput');
    var password = val('authPassInput');
    if (!phone || phoneDigits(phone).length < 11) return toast('Phone Required', 'Enter your mobile number, e.g. 0300 1234567.', 'warning');
    if (password.length < 6) return toast('Password too short', 'Use at least 6 characters.', 'warning');
    try {
      var res;
      if (A && A.authMode === 'signup') {
        var name = val('authNameInput');
        if (!name) return toast('Name Required', 'Please enter your full name.', 'warning');
        res = await sb.auth.signUp({
          email: phoneToEmail(phone), password: password,
          options: { data: { name: name, phone: phone, city: val('authCityInput') || 'Multan', address: val('authAddressInput'), ref: savedRef() } }
        });
        if (res.error) throw res.error;
        if (!res.data.session) {
          return toast('Almost done', 'Account created, but email confirmation is ON in Supabase. Turn it off (see SUPABASE_SETUP.md) and log in.', 'warning');
        }
        toast('Account Created!', 'Welcome ' + name + '!', 'success');
      } else {
        res = await sb.auth.signInWithPassword({ email: phoneToEmail(phone), password: password });
        if (res.error) throw new Error(/invalid/i.test(res.error.message) ? 'Wrong phone number or password.' : res.error.message);
        toast('Logged In', 'Welcome back!', 'success');
      }
      state.user = res.data.user;
      await loadMine();
      subscribeLive();
      if (A) A.isLoggedIn = true;
      if (typeof window.goToScreen === 'function') window.goToScreen(3); else rerender();
      renderPanel();
    } catch (e) {
      toast('Login failed', /already registered/i.test(errMsg(e)) ? 'This number already has an account. Please log in.' : errMsg(e), 'warning');
    }
    void D;
  }

  function requireLogin() {
    if (state.user) return true;
    toast('Please log in', 'Log in or sign up with your phone number first.', 'warning');
    var A = getApp();
    if (A) { A.authMode = 'login'; }
    if (typeof window.goToScreen === 'function') window.goToScreen(2);
    return false;
  }

  function categoryForTailor(tailorId) {
    var t = state.tailors.find(function (x) { return x.id === tailorId; });
    return t && t.category !== 'Both' ? t.category : null;
  }

  async function placeOrder(local) {
    var D = getDb(), A = getApp();
    var removeLocal = function () { if (D) D.orders = D.orders.filter(function (x) { return x !== local; }); };
    if (!requireLogin()) { removeLocal(); rerender(); return; }
    try {
      var known = state.tailors.some(function (x) { return x.id === local.tailorId; });
      var payload = Object.assign({}, local, {
        tailorId: known ? local.tailorId : 'AUTO',
        category: known ? categoryForTailor(local.tailorId) : null,
        city: local.city || (D && D.currentUser.city)
      });
      if (Number(state.settings.require_prepay) === 1 && !payload.paymentRef) {
        state.pendingOrder = { local: local, payload: payload };
        return askPayment();
      }
      state.pendingOrder = null;
      var row = await rpc('place_order', { p: payload });
      removeLocal();
      if (A) A.activeOrderId = row.id;
      await loadMine();
      var t = state.tailors.find(function (x) { return x.id === row.tailor_id; });
      toast('Order ' + row.id + ' placed', t ? 'Sent to ' + t.name + '. They have 30 minutes to accept.' : 'All tailors are busy. We will assign one automatically.', 'success');
      rerender();
    } catch (e) {
      removeLocal(); rerender();
      toast('Order not placed', errMsg(e), 'warning');
    }
  }

  function askPayment() {
    var po = state.pendingOrder; if (!po) return;
    var fee = Number(state.settings.booking_fee || 0);
    var credit = state.profile ? Number(state.profile.credit || 0) : 0;
    var amount = Number(po.payload.totalPrice || 0) + fee;
    var wallet = state.settings.platform_wallet && String(state.settings.platform_wallet) !== '0' ? String(state.settings.platform_wallet) : '';
    ensurePanelDom();
    document.getElementById('kcPanel').style.display = 'flex';
    document.getElementById('kcPanelBody').innerHTML =
      '<h3 style="margin:0 0 6px">Pay to confirm your order</h3>' +
      '<div style="' + CARD + '">Stitching: ' + pkr(po.payload.totalPrice) + '<br>Booking fee: ' + pkr(fee) +
      (credit > 0 ? '<br>Your credit (used automatically): up to ' + pkr(Math.min(credit, Math.round(amount * Number(state.settings.max_credit_share || 0.5)))) : '') +
      '<br><b>Send: ' + pkr(credit > 0 ? amount - Math.min(credit, Math.round(amount * Number(state.settings.max_credit_share || 0.5))) : amount) + '</b></div>' +
      '<p>Send the amount by JazzCash or EasyPaisa to <b>' + esc(wallet || '(number coming soon)') + '</b>, then enter the transaction ID from the SMS.</p>' +
      '<select id="kcPm" style="' + INPUT + '"><option>JazzCash</option><option>EasyPaisa</option></select>' +
      '<input id="kcPref" style="' + INPUT + '" placeholder="Transaction ID (TID)">' +
      '<button style="' + B_GREEN + '" onclick="KapraCloud.submitPayment()">Confirm order</button>' +
      '<button style="' + B_GREY + '" onclick="KapraCloud.cancelPayment()">Cancel</button>';
  }

  // Generic bridge for the old /api/v1 calls
  async function sync(method, endpoint, payload) {
    try {
      var m;
      if (method === 'POST' && endpoint === '/api/v1/orders') {
        var D = getDb();
        var local = D && D.orders.find(function (x) { return x.id === payload.id; });
        return placeOrder(local || payload);
      }
      if (!state.user) return;
      if ((m = endpoint.match(/^\/api\/v1\/orders\/([^/]+)\/chat$/))) {
        await rpc('send_chat', { p_order: m[1], p_text: payload.text });
      } else if ((m = endpoint.match(/^\/api\/v1\/tailors\/[^/]+\/reviews$/))) {
        await rpc('submit_review', { p_order: payload.orderId, p_stars: payload.stars, p_tag: payload.chip || null, p_comment: payload.comment || null });
      } else if (method === 'POST' && endpoint === '/api/v1/tailors') {
        if (state.profile && state.profile.role === 'admin') {
          return toast('Tailors sign up themselves', 'Ask the tailor to open "My Account → Open my tailor shop" in the app.', 'warning');
        }
        await rpc('register_tailor', { p: payload });
      } else if (method === 'PUT' && /^\/api\/v1\/users\//.test(endpoint)) {
        var cu = getDb().currentUser;
        await rpc('update_my_profile', { p: { name: cu.name, city: cu.city, address: cu.address } });
      } else {
        return; // auth/* and status are handled by their own hooks
      }
      refreshSoon();
    } catch (e) {
      toast('Could not save', errMsg(e), 'warning');
      refreshSoon();
    }
  }

  async function advanceOrder(orderId) {
    var o = state.orders.find(function (x) { return x.id === orderId; });
    if (!o) return toast('Not found', 'Pull to refresh and try again.', 'warning');
    if (o.state === 'pending_accept') return openPanel('tailor');
    if (o.status_index === 5) return askDeliveryCode(orderId);
    try { await rpc('advance_order', { p_order: orderId, p_otp: null }); toast('Updated', orderId + ': ' + STAGES[o.status_index + 1]); }
    catch (e) { toast('Could not update', errMsg(e), 'warning'); }
    refreshSoon();
  }

  // ---------------------------------------------------------------------------
  // My Account panel (rendered by this file so it doesn't clash with UI work)
  // ---------------------------------------------------------------------------
  function ensurePanelDom() {
    if (document.getElementById('kcFab')) return;
    var fab = document.createElement('button');
    fab.id = 'kcFab';
    fab.type = 'button';
    fab.setAttribute('aria-label', 'My Account');
    fab.style.cssText = 'position:fixed;left:12px;bottom:84px;z-index:9998;background:#065f46;color:#fff;border:2px solid #fbbf24;border-radius:999px;padding:8px 14px;font:700 12px system-ui;box-shadow:0 4px 14px rgba(0,0,0,.25)';
    fab.onclick = function () { openPanel(); };
    document.body.appendChild(fab);

    var ov = document.createElement('div');
    ov.id = 'kcPanel';
    ov.style.cssText = 'position:fixed;inset:0;z-index:9999;background:rgba(15,23,42,.55);display:none;align-items:flex-end;justify-content:center';
    ov.onclick = function (e) { if (e.target === ov) closePanel(); };
    ov.innerHTML = '<div id="kcPanelBody" style="background:#fff;width:100%;max-width:520px;max-height:88vh;overflow:auto;border-radius:18px 18px 0 0;padding:16px;font:13px system-ui;color:#0f172a"></div>';
    document.body.appendChild(ov);
  }

  function openPanel(tab) {
    ensurePanelDom();
    if (tab) state.panelTab = tab;
    else if (state.myTailor) state.panelTab = 'tailor';
    document.getElementById('kcPanel').style.display = 'flex';
    renderPanel();
    refreshSoon();
  }
  function closePanel() { var p = document.getElementById('kcPanel'); if (p) p.style.display = 'none'; }

  var BTN = 'display:inline-block;border:0;border-radius:10px;padding:7px 11px;font:700 12px system-ui;cursor:pointer;margin:2px';
  var B_GREEN = BTN + ';background:#065f46;color:#fff';
  var B_AMBER = BTN + ';background:#fbbf24;color:#0f172a';
  var B_GREY = BTN + ';background:#e2e8f0;color:#0f172a';
  var B_RED = BTN + ';background:#fee2e2;color:#991b1b';
  var CARD = 'border:1px solid #e2e8f0;border-radius:12px;padding:10px;margin:8px 0';
  var INPUT = 'width:100%;box-sizing:border-box;padding:8px;border:1px solid #cbd5e1;border-radius:8px;margin:3px 0;font:13px system-ui';

  function stateLabel(o) {
    if (o.state === 'pending_accept') return '⏳ Waiting for tailor to accept';
    if (o.state === 'unassigned') return '🔎 Finding a tailor';
    if (o.state === 'cancelled') return '✖ Cancelled' + (o.cancel_reason ? ' (' + o.cancel_reason + ')' : '');
    if (o.state === 'delivered') return '✅ Delivered';
    return '🧵 ' + STAGES[o.status_index];
  }

  function renderPanel() {
    var fab = document.getElementById('kcFab');
    if (fab) {
      var unread = state.notifications.filter(function (n) { return !n.read; }).length;
      var offers = state.myTailor ? state.orders.filter(isOfferForMe).length : 0;
      fab.textContent = (state.user ? '👤 My Account' : '👤 Login') + (offers ? ' • ' + offers + ' new order' + (offers > 1 ? 's' : '') : unread ? ' • ' + unread : '');
      fab.style.background = offers ? '#b45309' : '#065f46';
    }
    var body = document.getElementById('kcPanelBody');
    if (!body || document.getElementById('kcPanel').style.display === 'none') return;

    if (!state.user) {
      body.innerHTML = '<h3 style="margin:0 0 8px;font-size:16px">Kapra Silai account</h3>' +
        '<p>Log in or sign up with your phone number to place real orders and see them on any device.</p>' +
        '<button style="' + B_GREEN + '" onclick="KapraCloud.closePanel();appState.authMode=\'login\';goToScreen(2)">Log in / Sign up</button>' +
        '<button style="' + B_GREY + '" onclick="KapraCloud.closePanel()">Close</button>';
      return;
    }

    var isAdmin = state.profile && state.profile.role === 'admin';
    var tabs = [['orders', 'My orders'], ['tailor', state.myTailor ? 'My shop' : 'Open a shop'], ['alerts', 'Alerts']];
    if (isAdmin) tabs.push(['admin', 'Admin']);
    var head = '<div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:6px">' +
      '<strong style="font-size:15px">' + esc(state.profile ? state.profile.name : '') + '</strong>' +
      '<span><button style="' + B_GREY + '" onclick="KapraCloud.refresh()">↻</button><button style="' + B_GREY + '" onclick="KapraCloud.closePanel()">✕</button></span></div>' +
      '<div style="margin-bottom:8px">' + tabs.map(function (t) {
        return '<button style="' + (state.panelTab === t[0] ? B_GREEN : B_GREY) + '" onclick="KapraCloud.tab(\'' + t[0] + '\')">' + t[1] + '</button>';
      }).join('') + '</div>';

    var html = '';
    if (state.panelTab === 'orders') html = renderCustomerOrders();
    else if (state.panelTab === 'tailor') html = state.myTailor ? renderMyShop() : renderOpenShop();
    else if (state.panelTab === 'alerts') html = renderAlerts();
    else if (state.panelTab === 'admin' && isAdmin) html = renderAdmin();
    body.innerHTML = head + html +
      '<div style="margin-top:14px;text-align:right"><button style="' + B_RED + '" onclick="KapraCloud.logout()">Log out</button></div>';
  }

  function renderCustomerOrders() {
    var mine = state.orders.filter(function (o) { return o.customer_id === state.user.id; });
    var credit = state.profile ? Number(state.profile.credit || 0) : 0;
    var html = credit > 0 ? '<div style="' + CARD + ';background:#ecfdf5">🎁 You have <b>' + pkr(credit) + '</b> credit. It is used automatically on your next order.</div>' : '';
    if (state.profile && state.profile.referral_code) {
      var link = 'https://kaprasilai.pk/?ref=' + state.profile.referral_code;
      html += '<div style="' + CARD + '">Invite friends: you both get ' + pkr(state.settings.referral_credit || 100) + ' credit after their first order. Your code: <b>' + esc(state.profile.referral_code) + '</b> ' +
        '<a style="' + B_GREEN + ';text-decoration:none" target="_blank" rel="noopener" href="https://wa.me/?text=' + encodeURIComponent('Kapra Silai se silai karwayein, ghar se pickup! Mera link: ' + link) + '">Share on WhatsApp</a></div>';
    }
    if (!mine.length) return html + '<p>No orders yet. Tap <b>Book Now</b> to place your first order.</p>';
    return html + mine.map(function (o) {
      var t = state.tailors.find(function (x) { return x.id === o.tailor_id; });
      var code = state.secrets[o.id];
      var wa = t ? waLink(t.whatsapp || t.phone, 'Salam, about my Kapra Silai order ' + o.id) : '';
      return '<div style="' + CARD + '">' +
        '<div style="display:flex;justify-content:space-between"><b>' + esc(o.id) + '</b><span>' + pkr(o.total_price) + '</span></div>' +
        '<div>' + esc(o.garment_type || '') + (t ? ' • ' + esc(t.name) : '') + '</div>' +
        '<div style="margin:4px 0">' + stateLabel(o) + '</div>' +
        (o.deadline && o.state === 'active' ? '<div style="color:#64748b">Ready by ' + new Date(o.deadline).toLocaleDateString() + '</div>' : '') +
        (code && o.state === 'active' ? '<div style="margin:6px 0;padding:6px;background:#fef3c7;border-radius:8px">Delivery code: <b style="font-size:16px;letter-spacing:3px">' + esc(code) + '</b><br><small>Give this code to the tailor only when you receive your clothes.</small></div>' : '') +
        (wa ? '<a style="' + B_GREEN + ';text-decoration:none" href="' + esc(wa) + '" target="_blank" rel="noopener">WhatsApp tailor</a>' : '') +
        ((o.state === 'pending_accept' || o.state === 'unassigned' || (o.state === 'active' && o.status_index < 2))
          ? '<button style="' + B_RED + '" onclick="KapraCloud.cancel(\'' + esc(o.id) + '\')">Cancel order</button>' : '') +
        (o.state === 'delivered' && o.prepaid && !o.payout_released && !o.dispute
          ? '<button style="' + B_GREEN + '" onclick="KapraCloud.confirmReceived(\'' + esc(o.id) + '\')">All good, received</button>' +
            '<button style="' + B_RED + '" onclick="KapraCloud.reportProblem(\'' + esc(o.id) + '\')">Report a problem</button>' : '') +
        (o.dispute ? '<div style="color:#991b1b">Problem reported: ' + esc(o.dispute) + '</div>' : '') +
        (o.state === 'delivered' && !o.reviewed ? '<div style="color:#64748b">Please rate your tailor from the order screen.</div>' : '') +
        (o.refund_due > 0 ? '<div style="color:#991b1b">Refund due: ' + pkr(o.refund_due) + '</div>' : '') +
        '</div>';
    }).join('');
  }

  function isOfferForMe(o) {
    return !!state.myTailor && o.state === 'pending_accept' && (o.tailor_id === state.myTailor.id || (o.broadcast && !o.tailor_id));
  }

  function renderMyShop() {
    var t = state.myTailor, e = state.earnings || {};
    var offers = state.orders.filter(isOfferForMe);
    var active = state.orders.filter(function (o) { return o.tailor_id === t.id && o.state === 'active'; });
    var bal = Number(t.balance || 0);
    var html = '<div style="' + CARD + ';background:' + (t.status === 'active' ? '#ecfdf5' : '#fef2f2') + '">' +
      '<b>' + esc(t.name) + '</b> • ' + esc(t.city) + ' • ' + (t.status === 'active' ? '🟢 Receiving orders' : '🔴 Paused' + (t.pause_reason === 'commission_due' ? ' (commission due)' : t.pause_reason === 'low_rating' ? ' (low rating)' : '')) +
      '<div style="margin-top:6px">This month (' + esc(e.month || '') + '): <b>' + (e.delivered_orders || 0) + '</b> delivered • Sales ' + pkr(e.sales) +
      '<br>Your earnings: <b>' + pkr(e.your_earnings) + '</b> • Kapra Silai commission: ' + pkr(e.commission) + ' (' + Math.round(Number(t.commission_rate) * 100) + '%)</div>' +
      '<div style="margin-top:6px">' + (bal > 0 ? 'You owe commission: <b>' + pkr(bal) + '</b>' : bal < 0 ? 'Kapra Silai owes you: <b>' + pkr(-bal) + '</b>' : 'Balance: PKR 0') + '</div>' +
      (t.max_active < Number(state.settings.normal_max_active || 10) ? '<small>New shop: up to ' + t.max_active + ' open orders until you get ' + (state.settings.probation_good_reviews || 3) + ' ratings of 4+ stars (you have ' + t.good_reviews + ').</small><br>' : '') +
      (t.promo_orders_left > 0 ? '<small>🎁 Referral bonus: ' + Math.round(Number(t.promo_rate) * 100) + '% commission on your next ' + t.promo_orders_left + ' orders.</small><br>' : '') +
      '<small>Invite another tailor: they enter your shop code <b>' + esc(t.id) + '</b> when they sign up.</small>' +
      '</div>';

    html += '<h4 style="margin:10px 0 4px">New orders (' + offers.length + ')</h4>' + (offers.length ? offers.map(function (o) {
      var mins = o.accept_by ? Math.max(0, Math.round((new Date(o.accept_by) - Date.now()) / 60000)) : '';
      return '<div style="' + CARD + ';border-color:#f59e0b">' +
        '<b>' + esc(o.id) + '</b> • ' + esc(o.garment_type || '') + (o.express ? ' • ⚡ Express' : '') +
        '<div>Stitching ' + pkr(Number(o.total_price) + Number(o.credit_used || 0) - Number(o.booking_fee || 0)) + ' → you get <b>' + pkr(o.tailor_payout || Math.round((Number(o.total_price) + Number(o.credit_used || 0) - Number(o.booking_fee || 0)) * (1 - Number(t.commission_rate)))) + '</b> • ' + (o.prepaid ? 'Paid online' : 'Collect cash') + '</div>' +
        '<div>' + esc((o.data && o.data.pickupAddress) || o.city) + '</div>' +
        (o.broadcast ? '<div style="color:#b45309">Open to all tailors in ' + esc(o.city) + ': first to accept gets it</div>'
                     : '<div style="color:#b45309">Accept within ' + mins + ' min</div>') +
        '<button style="' + B_GREEN + '" onclick="KapraCloud.respond(\'' + esc(o.id) + '\',true)">Accept</button>' +
        '<button style="' + B_GREY + '" onclick="KapraCloud.respond(\'' + esc(o.id) + '\',false)">Decline</button></div>';
    }).join('') : '<p style="color:#64748b">No new orders right now. Keep this app open to get alerts.</p>');

    html += '<h4 style="margin:10px 0 4px">In progress (' + active.length + ')</h4>' + active.map(function (o) {
      var phone = o.data && o.data.customerPhone;
      var wa = phone ? waLink(phone, 'Salam, Kapra Silai tailor here about order ' + o.id) : '';
      var late = o.deadline && new Date(o.deadline) < new Date();
      return '<div style="' + CARD + '">' +
        '<b>' + esc(o.id) + '</b> • ' + esc(o.garment_type || '') + ' • ' + esc((o.data && o.data.customerName) || '') +
        '<div>' + stateLabel(o) + ' • due ' + (o.deadline ? new Date(o.deadline).toLocaleDateString() : '-') + (late ? ' <b style="color:#b91c1c">LATE</b>' : '') + '</div>' +
        '<div>' + esc((o.data && o.data.pickupAddress) || '') + '</div>' +
        (o.status_index < 5
          ? '<button style="' + B_GREEN + '" onclick="KapraCloud.advance(\'' + esc(o.id) + '\')">Mark: ' + STAGES[o.status_index + 1] + '</button>'
          : '<button style="' + B_AMBER + '" onclick="KapraCloud.askCode(\'' + esc(o.id) + '\')">Deliver (enter customer code)</button>') +
        (wa ? '<a style="' + B_GREY + ';text-decoration:none" href="' + esc(wa) + '" target="_blank" rel="noopener">WhatsApp customer</a>' : '') +
        '</div>';
    }).join('');

    html += '<h4 style="margin:12px 0 4px">Pay commission</h4>' +
      '<div style="' + CARD + '">Send the amount by JazzCash / EasyPaisa to the Kapra Silai number <b>' + esc(state.settings.platform_wallet && String(state.settings.platform_wallet) !== '0' ? state.settings.platform_wallet : '') + '</b>, then enter the transaction ID here. Your shop reopens automatically once it is confirmed.' +
      '<input id="kcPayAmt" style="' + INPUT + '" type="number" placeholder="Amount (PKR)" value="' + (bal > 0 ? bal : '') + '">' +
      '<select id="kcPayMethod" style="' + INPUT + '"><option>JazzCash</option><option>EasyPaisa</option><option>Bank transfer</option></select>' +
      '<input id="kcPayTxn" style="' + INPUT + '" placeholder="Transaction ID">' +
      '<button style="' + B_GREEN + '" onclick="KapraCloud.payCommission()">Submit payment</button></div>';

    html += '<h4 style="margin:12px 0 4px">Shop settings</h4><div style="' + CARD + '">' +
      'Stitching price (PKR)<input id="kcShopPrice" style="' + INPUT + '" type="number" value="' + esc(t.base_price) + '">' +
      'Days to finish<input id="kcShopDays" style="' + INPUT + '" type="number" value="' + esc(t.turnaround_days) + '">' +
      'WhatsApp number<input id="kcShopWa" style="' + INPUT + '" value="' + esc(t.whatsapp || '') + '">' +
      'JazzCash / EasyPaisa number for payouts<input id="kcShopWallet" style="' + INPUT + '" value="' + esc(t.wallet_number || '') + '">' +
      '<button style="' + B_GREEN + '" onclick="KapraCloud.saveShop()">Save</button></div>';
    return html;
  }

  function renderOpenShop() {
    var D = getDb();
    var cities = (D && D.cities) || ['Multan', 'Lahore', 'Karachi', 'Islamabad', 'Rawalpindi'];
    return '<div style="' + CARD + '"><b>Are you a tailor? Get orders from customers near you.</b>' +
      '<p style="color:#475569">Free to join. Kapra Silai keeps ' + Math.round(Number(state.settings.default_commission_rate || 0.15) * 100) + '% commission only on completed orders' +
      (Number(state.settings.founding_slots) > 0 ? ' (founding tailors pay ' + Math.round(Number(state.settings.founding_rate || 0.1) * 100) + '% for a limited time)' : '') +
      '. New shops start with ' + (state.settings.probation_max_active || 2) + ' open orders at a time.</p>' +
      'Shop name<input id="kcNewName" style="' + INPUT + '" placeholder="e.g. Bhatti G Tailors">' +
      'City<select id="kcNewCity" style="' + INPUT + '">' + cities.map(function (c) { return '<option>' + esc(c) + '</option>'; }).join('') + '</select>' +
      'Area / shop address<input id="kcNewArea" style="' + INPUT + '" placeholder="Shop 4, Jalilabad">' +
      'I stitch<select id="kcNewCat" style="' + INPUT + '"><option value="Men">Gents</option><option value="Women">Ladies</option><option value="Both">Both</option></select>' +
      'Stitching price (PKR)<input id="kcNewPrice" style="' + INPUT + '" type="number" value="1500">' +
      'Days to finish<input id="kcNewDays" style="' + INPUT + '" type="number" value="3">' +
      'WhatsApp number<input id="kcNewWa" style="' + INPUT + '" placeholder="0300 1234567" value="' + esc(state.profile ? state.profile.phone || '' : '') + '">' +
      'JazzCash / EasyPaisa number for payouts<input id="kcNewWallet" style="' + INPUT + '" placeholder="0300 1234567">' +
      'Referred by a tailor? Their shop code (optional)<input id="kcNewRef" style="' + INPUT + '" placeholder="TLR-101">' +
      '<label style="display:block;margin:6px 0"><input id="kcNewWomen" type="checkbox"> Women-run workshop</label>' +
      '<button style="' + B_GREEN + '" onclick="KapraCloud.openShop()">Open my shop</button></div>';
  }

  function renderAlerts() {
    if (!state.notifications.length) return '<p>No alerts yet.</p>';
    return state.notifications.map(function (n) {
      return '<div style="' + CARD + (n.read ? '' : ';background:#f0fdf4') + '"><b>' + esc(n.title) + '</b>' +
        (n.body ? '<div>' + esc(n.body) + '</div>' : '') +
        '<small style="color:#64748b">' + new Date(n.created_at).toLocaleString() + '</small></div>';
    }).join('') + '<button style="' + B_GREY + '" onclick="KapraCloud.markRead()">Mark all read</button>';
  }

  function renderAdmin() {
    var a = state.admin || {};
    var row = function (k, v) { return '<tr><td style="padding:3px 6px">' + k + '</td><td style="padding:3px 6px;text-align:right"><b>' + v + '</b></td></tr>'; };
    var html = '<div style="' + CARD + '"><b>This month (' + esc(a.month || '') + ')</b><table style="width:100%">' +
      row('Orders placed', a.orders || 0) + row('Delivered', a.delivered || 0) + row('Sales', pkr(a.sales)) +
      row('Commission earned', pkr(a.commission_earned)) + row('Commission tailors still owe', pkr(a.commission_owed_by_tailors)) +
      row('Payouts due to tailors', pkr(a.payouts_due_to_tailors)) + row('Refunds due', pkr(a.refunds_due)) +
      row('Booking fees', pkr(a.booking_fees)) +
      row('Tailors active / paused', (a.tailors_active || 0) + ' / ' + (a.tailors_paused || 0)) + row('Orders waiting for a tailor', a.unassigned_orders || 0) +
      row('Open customer problems', a.open_disputes || 0) +
      '</table></div>';
    html += '<h4 style="margin:10px 0 4px">Commission payments to check (' + state.pendingPayments.length + ')</h4>' +
      '<small>Check your JazzCash/EasyPaisa SMS for the transaction ID, then confirm.</small>' +
      state.pendingPayments.map(function (p) {
        return '<div style="' + CARD + '">' + esc(p.tailor_id) + ' • ' + pkr(p.amount) + ' • ' + esc(p.method) + ' • TXN <b>' + esc(p.txn_ref) + '</b><br>' +
          '<button style="' + B_GREEN + '" onclick="KapraCloud.decide(' + Number(p.id) + ',true)">Confirm</button>' +
          '<button style="' + B_RED + '" onclick="KapraCloud.decide(' + Number(p.id) + ',false)">Reject</button></div>';
      }).join('');
    html += '<h4 style="margin:10px 0 4px">Today\'s payout list (send by Raast / JazzCash)</h4>' + (state.payoutsDue.length ? state.payoutsDue.map(function (t) {
      return '<div style="' + CARD + '">' + esc(t.name) + ' (' + esc(t.tailor_id) + ') • <b>' + pkr(t.amount) + '</b> → ' + esc(t.wallet_number || 'no number') + '<br>' +
        '<input id="kcPo_' + esc(t.tailor_id) + '" style="' + INPUT + '" placeholder="Transaction ID after you send it">' +
        '<button style="' + B_GREEN + '" onclick="KapraCloud.recordPayout(\'' + esc(t.tailor_id) + '\',' + Number(t.amount) + ')">Mark paid</button></div>';
    }).join('') : '<p style="color:#64748b">Nothing due.</p>');
    html += '<h4 style="margin:10px 0 4px">Customer problems (' + state.disputes.length + ')</h4>' + state.disputes.map(function (o) {
      return '<div style="' + CARD + '"><b>' + esc(o.id) + '</b> • ' + esc(o.tailor_id) + ' • ' + pkr(o.total_price) + '<br>' + esc(o.dispute) + '<br>' +
        '<button style="' + B_GREEN + '" onclick="KapraCloud.resolve(\'' + esc(o.id) + '\',true)">Pay tailor</button>' +
        '<button style="' + B_RED + '" onclick="KapraCloud.resolve(\'' + esc(o.id) + '\',false)">Refund customer</button></div>';
    }).join('');
    html += '<h4 style="margin:10px 0 4px">Paused tailors to review (' + state.flagged.length + ')</h4>' + state.flagged.map(function (t) {
      return '<div style="' + CARD + '">' + esc(t.name) + ' (' + esc(t.id) + ', ' + esc(t.city) + ') • ' + esc(t.pause_reason || '') + ' • ★' + esc(t.rating) + ' • late ' + esc(t.late_count) +
        (t.whatsapp ? ' <a href="' + esc(waLink(t.whatsapp)) + '" target="_blank" rel="noopener">WhatsApp</a>' : '') + '<br>' +
        '<button style="' + B_GREEN + '" onclick="KapraCloud.reopen(\'' + esc(t.id) + '\')">Reopen shop</button></div>';
    }).join('');
    return html;
  }

  function askDeliveryCode(orderId) {
    ensurePanelDom();
    document.getElementById('kcPanel').style.display = 'flex';
    document.getElementById('kcPanelBody').innerHTML =
      '<h3 style="margin:0 0 6px">Deliver ' + esc(orderId) + '</h3>' +
      '<p>Ask the customer for the 4-digit delivery code shown in their app.</p>' +
      '<input id="kcOtp" style="' + INPUT + ';font-size:20px;letter-spacing:6px;text-align:center" inputmode="numeric" maxlength="4" placeholder="____">' +
      '<button style="' + B_GREEN + '" onclick="KapraCloud.deliver(\'' + esc(orderId) + '\')">Confirm delivery</button>' +
      '<button style="' + B_GREY + '" onclick="KapraCloud.tab(\'tailor\')">Back</button>';
  }

  // ---------------------------------------------------------------------------
  // Actions used by the panel buttons
  // ---------------------------------------------------------------------------
  function act(fn, okTitle) {
    return async function () {
      try { var r = await fn.apply(null, arguments); if (okTitle) toast(okTitle, typeof r === 'string' ? r : ''); }
      catch (e) { toast('Not done', errMsg(e), 'warning'); }
      await loadMine().catch(function () {});
      rerender();
    };
  }
  var val = function (id) { var el = document.getElementById(id); return el ? String(el.value || '').trim() : ''; };

  var api = {
    enabled: enabled,
    bootstrap: bootstrap,
    handleAuth: handleAuth,
    sync: sync,
    advanceOrder: advanceOrder,
    openPanel: openPanel,
    closePanel: closePanel,
    askCode: askDeliveryCode,
    tab: function (t) { state.panelTab = t; renderPanel(); },
    refresh: function () { refreshSoon(); },
    respond: act(function (id, yes) { return rpc('tailor_respond', { p_order: id, p_accept: yes }).then(function () { return yes ? 'Order accepted. The customer has been told.' : 'Order passed to another tailor.'; }); }, 'Done'),
    advance: act(function (id) { return advanceOrder(id); }),
    deliver: act(function (id) {
      return rpc('advance_order', { p_order: id, p_otp: val('kcOtp') }).then(function () { state.panelTab = 'tailor'; return 'Order delivered. Earnings updated.'; });
    }, 'Delivered'),
    cancel: act(function (id) { return rpc('cancel_order', { p_order: id, p_reason: 'Cancelled by customer' }).then(function () { return 'Order cancelled.'; }); }, 'Cancelled'),
    submitPayment: function () {
      var po = state.pendingOrder; if (!po) return;
      if (!val('kcPref')) return toast('Transaction ID needed', 'Enter the TID from your JazzCash/EasyPaisa SMS.', 'warning');
      po.local.paymentMethod = val('kcPm');
      po.local.paymentRef = val('kcPref');
      closePanel();
      placeOrder(po.local);
    },
    cancelPayment: function () {
      var po = state.pendingOrder; state.pendingOrder = null;
      var D = getDb(); if (po && D) D.orders = D.orders.filter(function (x) { return x !== po.local; });
      closePanel(); rerender();
      toast('Order not placed', 'You can book again any time.', 'warning');
    },
    confirmReceived: act(function (id) { return rpc('confirm_received', { p_order: id }).then(function () { return 'Thank you! Please rate your tailor.'; }); }, 'Confirmed'),
    reportProblem: function (id) {
      var body = document.getElementById('kcPanelBody');
      body.innerHTML = '<h3 style="margin:0 0 6px">Problem with ' + esc(id) + '</h3><p>Tell us what is wrong. The tailor\'s payment is held until it is sorted out.</p>' +
        '<textarea id="kcProblem" style="' + INPUT + ';height:90px" placeholder="e.g. sleeves 1 inch short"></textarea>' +
        '<button style="' + B_RED + '" onclick="KapraCloud.sendProblem(\'' + esc(id) + '\')">Send</button>' +
        '<button style="' + B_GREY + '" onclick="KapraCloud.tab(\'orders\')">Back</button>';
    },
    sendProblem: act(function (id) { var t = val('kcProblem'); state.panelTab = 'orders'; return rpc('report_problem', { p_order: id, p_text: t }).then(function () { return 'Sent. Your tailor and Kapra Silai have been told.'; }); }, 'Reported'),
    resolve: act(function (id, pay) { return rpc('admin_resolve_dispute', { p_order: id, p_release: pay }).then(function () { return pay ? 'Tailor will be paid.' : 'Marked for refund.'; }); }, 'Saved'),
    reopen: act(function (id) { return rpc('admin_reopen_tailor', { p_tailor: id }).then(function () { return 'Shop reopened.'; }); }, 'Saved'),
    openShop: act(function () {
      if (!val('kcNewName')) throw new Error('Please enter your shop name.');
      return rpc('register_tailor', { p: {
        name: val('kcNewName'), city: val('kcNewCity'), area: val('kcNewArea'), category: val('kcNewCat'),
        basePrice: Number(val('kcNewPrice')) || 1500, turnaroundDays: Number(val('kcNewDays')) || 3,
        whatsapp: phoneDigits(val('kcNewWa')), phone: val('kcNewWa'),
        walletNumber: val('kcNewWallet') || val('kcNewWa'), referralTailorId: val('kcNewRef'),
        womenEmpowerment: !!(document.getElementById('kcNewWomen') || {}).checked
      } }).then(function () { state.panelTab = 'tailor'; return 'Your shop is live. Keep the app open to receive orders.'; });
    }, 'Shop opened'),
    saveShop: act(function () {
      return rpc('update_my_shop', { p: { basePrice: Number(val('kcShopPrice')) || null, turnaroundDays: Number(val('kcShopDays')) || null, whatsapp: val('kcShopWa'), walletNumber: val('kcShopWallet') } })
        .then(function () { return loadTailors(); }).then(function () { return 'Shop updated.'; });
    }, 'Saved'),
    payCommission: act(function () {
      var amt = Number(val('kcPayAmt'));
      if (!(amt > 0) || !val('kcPayTxn')) throw new Error('Enter the amount and the transaction ID.');
      return rpc('report_commission_payment', { p_amount: amt, p_method: val('kcPayMethod'), p_txn: val('kcPayTxn') })
        .then(function () { return 'Payment submitted. It will be confirmed soon.'; });
    }, 'Submitted'),
    decide: act(function (id, ok) { return rpc('admin_decide_commission_payment', { p_id: id, p_confirm: ok }).then(function () { return ok ? 'Confirmed.' : 'Rejected.'; }); }, 'Saved'),
    recordPayout: act(function (tid, amt) { return rpc('admin_record_payout', { p_tailor: tid, p_amount: amt, p_method: 'JazzCash', p_txn: val('kcPo_' + tid) }).then(function () { return 'Payout recorded.'; }); }, 'Saved'),
    markRead: act(function () { return sb.from('notifications').update({ read: true }).eq('user_id', state.user.id).eq('read', false); }),
    logout: act(function () {
      return sb.auth.signOut().then(function () {
        state.user = null; state.profile = null; state.myTailor = null; state.orders = []; state.notifications = [];
        var A = getApp(); if (A) A.isLoggedIn = false;
        closePanel();
        return 'Logged out.';
      });
    }, 'Bye'),
    _state: state
  };
  window.KapraCloud = api;

  // ---------------------------------------------------------------------------
  // Start
  // ---------------------------------------------------------------------------
  async function start() {
    var cfg = readConfig();
    if (!cfg.url || !cfg.key) return; // offline demo mode
    try {
      if (!(window.supabase && window.supabase.createClient)) await loadScript(SUPABASE_JS);
      sb = window.supabase.createClient(cfg.url, cfg.key, { auth: { persistSession: true, autoRefreshToken: true } });
      var s = await sb.auth.getSession();
      state.user = s.data && s.data.session ? s.data.session.user : null;
      sb.auth.onAuthStateChange(function (_evt, session) { state.user = session ? session.user : null; });
      ensurePanelDom();
      await bootstrap(false);
      setInterval(function () { if (document.visibilityState === 'visible') refreshSoon(); }, 60000);
    } catch (e) {
      console.warn('[KapraCloud] could not start', e);
      sb = null;
    }
  }

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start);
  else start();
})();
