import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bett_box/common/device_identity.dart';
import 'package:bett_box/common/preferences.dart';
import 'package:bett_box/common/print.dart';
import 'package:bett_box/common/token_vault.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 账户订阅流量信息，来自订阅响应头 subscription-userinfo。
class AppTraffic {
  const AppTraffic({
    this.upload = 0,
    this.download = 0,
    this.used = 0,
    this.total = 0,
  });

  final int upload;
  final int download;
  final int used;
  final int total;

  static AppTraffic? fromJson(Object? json) {
    if (json is! Map) {
      return null;
    }
    int read(String key) {
      final value = json[key];
      if (value is num) {
        return value.toInt();
      }
      return int.tryParse('${value ?? ''}') ?? 0;
    }

    return AppTraffic(
      upload: read('upload'),
      download: read('download'),
      used: read('used'),
      total: read('total'),
    );
  }

  String get usedText => appFormatBytes(used);

  String get totalText => total <= 0 ? '不限' : appFormatBytes(total);

  double get ratio =>
      total <= 0 ? 0 : (used / total).clamp(0.0, 1.0).toDouble();
}

/// 单个订阅（一个套餐周期内的分配）。
class AppSubscription {
  const AppSubscription({
    required this.id,
    required this.planName,
    required this.expiresOn,
    this.expiresAt = '',
    required this.daysLeft,
    required this.expired,
    required this.subUrl,
    this.traffic,
  });

  final int id;
  final String planName;

  /// 到期日期（服务端 expires_on，通常只有年月日）。
  final String expiresOn;

  /// 到期精确时刻（服务端 expires_at，形如 2026-12-02 11:00:00）。
  /// 后台改过精确到期时间时以本字段为准，空串表示服务端未下发。
  final String expiresAt;
  final int daysLeft;
  final bool expired;
  final String subUrl;
  final AppTraffic? traffic;

  static AppSubscription fromJson(Map<String, dynamic> json) {
    return AppSubscription(
      id: (json['id'] as num?)?.toInt() ?? 0,
      planName: json['plan_name']?.toString() ?? '',
      expiresOn: json['expires_on']?.toString() ?? '',
      expiresAt: json['expires_at']?.toString() ?? '',
      daysLeft: (json['days_left'] as num?)?.toInt() ?? -1,
      expired: json['expired'] == true,
      subUrl: json['sub_url']?.toString() ?? '',
      traffic: AppTraffic.fromJson(json['traffic']),
    );
  }

  /// 展示用到期时间：有精确时刻（expires_at）时显示到分钟，否则退回日期。
  String get expiresText {
    final exact = expiresAt.trim();
    if (exact.isEmpty) return expiresOn.trim();
    final normalized = exact.replaceAll('/', '-').replaceFirst(' ', 'T');
    final at = DateTime.tryParse(normalized);
    if (at == null) return exact;
    String two(int v) => v.toString().padLeft(2, '0');
    return '${at.year}-${two(at.month)}-${two(at.day)} '
        '${two(at.hour)}:${two(at.minute)}';
  }

  String get statusText {
    if (expired) {
      return '已到期';
    }
    if (daysLeft < 0) {
      return '长期有效';
    }
    return '剩余 $daysLeft 天';
  }
}

/// 账号信息。
class AppAccount {
  const AppAccount({
    required this.id,
    required this.email,
    required this.username,
    required this.displayName,
    required this.balance,
    required this.isActive,
  });

  final int id;
  final String email;
  final String username;
  final String displayName;
  final double balance;
  final bool isActive;

  String get name {
    if (displayName.isNotEmpty) {
      return displayName;
    }
    if (username.isNotEmpty) {
      return username;
    }
    return email;
  }

  static AppAccount fromJson(Map<String, dynamic> json) {
    return AppAccount(
      id: (json['id'] as num?)?.toInt() ?? 0,
      email: json['email']?.toString() ?? '',
      username: json['username']?.toString() ?? '',
      displayName: json['display_name']?.toString() ?? '',
      balance: (json['balance'] as num?)?.toDouble() ?? 0,
      isActive: json['is_active'] != false,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'email': email,
    'username': username,
    'display_name': displayName,
    'balance': balance,
    'is_active': isActive,
  };
}

/// 登录 / 刷新接口返回的完整数据。
class AppAccountData {
  const AppAccountData({
    required this.siteName,
    required this.account,
    required this.subscriptions,
    this.primary,
  });

  final String siteName;
  final AppAccount account;
  final List<AppSubscription> subscriptions;
  final AppSubscription? primary;

  static AppAccountData fromJson(Map<String, dynamic> json) {
    final rawAccount = json['account'];
    final rawSubs = json['subscriptions'];
    final subscriptions = <AppSubscription>[];
    if (rawSubs is List) {
      for (final item in rawSubs) {
        if (item is Map) {
          subscriptions.add(
            AppSubscription.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    final rawPrimary = json['primary'];
    return AppAccountData(
      siteName: json['site_name']?.toString() ?? '',
      account: rawAccount is Map
          ? AppAccount.fromJson(Map<String, dynamic>.from(rawAccount))
          : const AppAccount(
              id: 0,
              email: '',
              username: '',
              displayName: '',
              balance: 0,
              isActive: false,
            ),
      subscriptions: subscriptions,
      primary: rawPrimary is Map
          ? AppSubscription.fromJson(Map<String, dynamic>.from(rawPrimary))
          : null,
    );
  }

  Map<String, dynamic> toJson() => {
    'site_name': siteName,
    'account': account.toJson(),
    'subscriptions': [
      for (final item in subscriptions)
        {
          'id': item.id,
          'plan_name': item.planName,
          'expires_on': item.expiresOn,
          'expires_at': item.expiresAt,
          'days_left': item.daysLeft,
          'expired': item.expired,
          'sub_url': item.subUrl,
          'traffic': item.traffic == null
              ? null
              : {
                  'upload': item.traffic!.upload,
                  'download': item.traffic!.download,
                  'used': item.traffic!.used,
                  'total': item.traffic!.total,
                },
        },
    ],
    'primary': primary == null
        ? null
        : {
            'id': primary!.id,
            'plan_name': primary!.planName,
            'expires_on': primary!.expiresOn,
            'expires_at': primary!.expiresAt,
            'days_left': primary!.daysLeft,
            'expired': primary!.expired,
            'sub_url': primary!.subUrl,
            'traffic': primary!.traffic == null
                ? null
                : {
                    'upload': primary!.traffic!.upload,
                    'download': primary!.traffic!.download,
                    'used': primary!.traffic!.used,
                    'total': primary!.traffic!.total,
                  },
          },
  };
}

/// 可购买套餐（服务端 /api/app/shop 返回）。
class AppPlan {
  const AppPlan({
    required this.id,
    required this.name,
    required this.price,
    required this.months,
    required this.description,
    this.days = 0,
    this.periodTextOverride = '',
    this.features = const <String>[],
    this.tierLabel = '',
  });

  final int id;
  final String name;
  final double price;
  final int months;
  final String description;

  /// 按天套餐的有效天数（服务端新增字段，0 表示按月/永久）。
  final int days;

  /// 服务端下发的时长文案（如「1 天」「3 个月」），为空时本地按 months/days 推算。
  final String periodTextOverride;

  /// 服务端从套餐富文本解析出的逐条要点（流量、设备数、节点等）。
  final List<String> features;

  /// 线路等级标签：普通线路 / 高级线路 / 专线 / 定制。
  final String tierLabel;

  /// 服务端用 months<=0 且 days<=0 表示永久套餐；days>0 表示按天有效期。
  String get periodText {
    if (periodTextOverride.isNotEmpty) {
      return periodTextOverride;
    }
    if (days > 0) {
      return '$days 天';
    }
    if (months <= 0) {
      return '永久';
    }
    if (months % 12 == 0) {
      return '${months ~/ 12} 年';
    }
    return '$months 个月';
  }

  /// 折合每月价格，用于长期套餐的性价比提示。
  String get monthlyHint {
    if (days > 0 || months <= 1 || price <= 0) {
      return '';
    }
    final per = price / months;
    return '折合 ¥${per.toStringAsFixed(per >= 10 ? 1 : 2)}/月';
  }

  /// 站点套餐详情是富文本，这里剥离标签供列表展示。
  String get summary {
    final text = description
        .replaceAll(RegExp(r'<[^>]*>'), ' ')
        .replaceAll('&nbsp;', ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return text.isEmpty ? '下单后由管理员确认收款并自动分配订阅' : text;
  }

  /// 列表展示用的要点：优先用服务端解析结果，回退到摘要文本。
  List<String> get bullets {
    if (features.isNotEmpty) {
      return features;
    }
    return <String>[summary];
  }

  static AppPlan fromJson(Map<String, dynamic> json) {
    final features = <String>[];
    final rawFeatures = json['features'];
    if (rawFeatures is List) {
      for (final item in rawFeatures) {
        final text = item?.toString().trim() ?? '';
        if (text.isNotEmpty) {
          features.add(text);
        }
      }
    }
    return AppPlan(
      id: (json['id'] as num?)?.toInt() ?? 0,
      name: json['name']?.toString() ?? '',
      price: (json['price'] as num?)?.toDouble() ?? 0,
      months: (json['months'] as num?)?.toInt() ?? 0,
      days: (json['days'] as num?)?.toInt() ?? 0,
      periodTextOverride: json['period_text']?.toString() ?? '',
      description: json['description']?.toString() ?? '',
      features: features,
      tierLabel: json['tier_label']?.toString() ?? '',
    );
  }
}

/// App 内订单（支付宝口令支付）。
class AppOrder {
  const AppOrder({
    required this.id,
    required this.planName,
    required this.amount,
    required this.status,
    required this.statusLabel,
    required this.alipayCode,
    required this.createdAt,
    required this.canClaim,
  });

  final int id;
  final String planName;
  final double amount;
  final String status;
  final String statusLabel;
  final String alipayCode;
  final String createdAt;
  final bool canClaim;

  bool get approved => status == 'approved';

  /// 已下单但还没粘贴口令。
  bool get waitingCode => status == 'pending' && alipayCode.isEmpty;

  /// 已粘贴口令，等待管理员确认收款。
  bool get waitingReview => status == 'pending' && alipayCode.isNotEmpty;

  static AppOrder fromJson(Map<String, dynamic> json) {
    return AppOrder(
      id: (json['id'] as num?)?.toInt() ?? 0,
      planName: json['plan_name']?.toString() ?? '',
      amount: (json['amount'] as num?)?.toDouble() ?? 0,
      status: json['status']?.toString() ?? '',
      statusLabel: json['status_label']?.toString() ?? '',
      alipayCode: json['alipay_code']?.toString() ?? '',
      createdAt: json['created_at']?.toString() ?? '',
      canClaim: json['can_claim'] == true,
    );
  }
}

/// 套餐中心聚合数据：套餐、订单、站点付款说明与余额。
/// 可续费订阅（服务端 /api/app/shop 的 renewal 字段）。
class AppRenewal {
  const AppRenewal({
    required this.allocationId,
    required this.planId,
    required this.planName,
    required this.price,
    required this.months,
    this.days = 0,
    this.periodTextOverride = '',
    required this.expiresOn,
    required this.newExpiresOn,
    required this.daysLeft,
    required this.expired,
    required this.permanent,
  });

  final int allocationId;
  final int planId;
  final String planName;
  final double price;
  final int months;
  final int days;
  final String periodTextOverride;
  final String expiresOn;
  final String newExpiresOn;
  final int daysLeft;
  final bool expired;
  final bool permanent;

  /// 续费周期文案：1 天 / 1 个月 / 3 个月 / 1 年；months<=0 且 days<=0 视为永久。
  String get periodText {
    if (periodTextOverride.isNotEmpty) {
      return periodTextOverride;
    }
    if (days > 0) {
      return '$days 天';
    }
    if (months <= 0) {
      return '永久';
    }
    if (months % 12 == 0) {
      return '${months ~/ 12} 年';
    }
    return '$months 个月';
  }

  static AppRenewal fromJson(Map<String, dynamic> json) {
    return AppRenewal(
      allocationId: (json['allocation_id'] as num?)?.toInt() ?? 0,
      planId: (json['plan_id'] as num?)?.toInt() ?? 0,
      planName: json['plan_name']?.toString() ?? '',
      price: (json['price'] as num?)?.toDouble() ?? 0,
      months: (json['months'] as num?)?.toInt() ?? 0,
      days: (json['days'] as num?)?.toInt() ?? 0,
      periodTextOverride: json['period_text']?.toString() ?? '',
      expiresOn: json['expires_on']?.toString() ?? '',
      newExpiresOn: json['new_expires_on']?.toString() ?? '',
      daysLeft: (json['days_left'] as num?)?.toInt() ?? -1,
      expired: json['expired'] == true,
      permanent: json['permanent'] == true,
    );
  }
}

class AppShopData {
  const AppShopData({
    required this.plans,
    required this.orders,
    required this.payGuide,
    required this.balance,
    required this.codeLimit,
    this.renewal,
  });

  final List<AppPlan> plans;
  final List<AppOrder> orders;
  final String payGuide;
  final double balance;
  final int codeLimit;

  /// 当前可续费的订阅（最早到期的有效订阅优先），无订阅时为 null。
  final AppRenewal? renewal;

  static AppShopData fromJson(Map<String, dynamic> json) {
    final plans = <AppPlan>[];
    final rawPlans = json['plans'];
    if (rawPlans is List) {
      for (final item in rawPlans) {
        if (item is Map) {
          plans.add(AppPlan.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final orders = <AppOrder>[];
    final rawOrders = json['orders'];
    if (rawOrders is List) {
      for (final item in rawOrders) {
        if (item is Map) {
          orders.add(AppOrder.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return AppShopData(
      plans: plans,
      orders: orders,
      payGuide: json['pay_guide']?.toString() ?? '',
      balance: (json['balance'] as num?)?.toDouble() ?? 0,
      codeLimit: (json['code_limit'] as num?)?.toInt() ?? 180,
      renewal: json['renewal'] is Map
          ? AppRenewal.fromJson(
              Map<String, dynamic>.from(json['renewal'] as Map),
            )
          : null,
    );
  }
}

/// 客户端公告（服务端 /api/app/notice 返回）。
///
/// 后台「用户管理 → 客户端公告」发布后，publishedAt 会更新；
/// 客户端把它与本地已读时间比较，不一致就展示红点。
class AppNotice {
  final String title;
  final String content;

  /// 服务端发布/更新时间（ISO 8601，UTC），未发布时为空串。
  final String publishedAt;

  const AppNotice({
    this.title = '',
    this.content = '',
    this.publishedAt = '',
  });

  bool get hasNotice => title.trim().isNotEmpty || content.trim().isNotEmpty;

  factory AppNotice.fromJson(Map<String, dynamic> json) {
    return AppNotice(
      title: (json['title'] ?? '').toString(),
      content: (json['content'] ?? '').toString(),
      publishedAt: (json['published_at'] ?? '').toString(),
    );
  }
}

class AppApiException implements Exception {
  AppApiException(
    this.message, {
    this.code = '',
    this.retryAfter = 0,
    this.remaining = -1,
  });

  final String message;

  /// 服务端业务错误码：EMAIL_NOT_FOUND / INVALID_PASSWORD / LOCKED 等。
  final String code;

  /// 锁定剩余秒数（仅 code = LOCKED 时有意义）。
  final int retryAfter;

  /// 剩余可尝试次数（-1 表示服务端未给出）。
  final int remaining;

  bool get locked => code == 'LOCKED' && retryAfter > 0;

  @override
  String toString() => message;
}

/// 在线设备条目（服务端 DEVICE_LIMIT 响应里的 devices 数组）。
class AppDeviceInfo {
  const AppDeviceInfo({this.id = '', this.platform = '', this.deviceName = ''});

  final String id;
  final String platform;
  final String deviceName;

  String get label {
    if (deviceName.trim().isNotEmpty) {
      return deviceName.trim();
    }
    switch (platform) {
      case 'android':
        return '安卓设备';
      case 'windows':
        return 'Windows 电脑';
      case 'macos':
        return 'Mac 电脑';
      case 'linux':
        return 'Linux 电脑';
      case 'ios':
        return 'iPhone';
    }
    return '其他设备';
  }

  static AppDeviceInfo fromJson(Object? raw) {
    if (raw is! Map) {
      return const AppDeviceInfo();
    }
    return AppDeviceInfo(
      id: raw['id']?.toString() ?? '',
      platform: raw['platform']?.toString() ?? '',
      deviceName: raw['device_name']?.toString() ?? '',
    );
  }
}

/// 登录被「套餐同时在线设备数」拦截：带上限、套餐名与在线设备列表，
/// 界面据此弹出「强制退出其他设备并登录」确认框。
class AppDeviceLimitException extends AppApiException {
  AppDeviceLimitException(
    super.message, {
    this.limit = 0,
    this.onlineCount = 0,
    this.planName = '',
    this.devices = const [],
    this.canForce = true,
  });

  final int limit;
  final int onlineCount;
  final String planName;
  final List<AppDeviceInfo> devices;
  final bool canForce;
}

/// 设备心跳结果（POST /api/app/heartbeat）。
///
/// 服务端判定窗口为「最近 5 分钟内有活动」，客户端前台按 90s 轮询。
/// 非 2xx 响应里的 `code` 必须原样带回，便于上层区分「被踢」「超限」与普通失效。
class HeartbeatResult {
  const HeartbeatResult({
    this.ok = false,
    this.online = false,
    this.limit = 0,
    this.onlineDevices = 0,
    this.usedDevices = 0,
    this.statusCode = 0,
    this.code = '',
    this.message = '',
  });

  final bool ok;
  final bool online;

  /// 设备名额上限，0 表示不限制。
  final int limit;
  final int onlineDevices;
  final int usedDevices;

  final int statusCode;
  final String code;
  final String message;

  /// 401 + DEVICE_KICKED：本机已被移出登录状态。
  bool get kicked => statusCode == 401 && code == 'DEVICE_KICKED';

  /// 409 + DEVICE_LIMIT：本机未登记上，需引导用户强制退出其他设备后重新登录。
  bool get limitReached => statusCode == 409 || code == 'DEVICE_LIMIT';

  /// 401 且不是被踢：token 过期，走统一登录失效流程。
  bool get tokenInvalid => statusCode == 401 && !kicked;
}

/// 余额支付下单失败：余额不足时带上缺口金额，便于引导去充值。
class AppPurchaseException extends AppApiException {
  AppPurchaseException(
    super.message, {
    this.shortfall = 0,
    this.needRecharge = false,
  });

  final double shortfall;
  final bool needRecharge;
}

/// App 内充值申请（支付宝口令红包）。
class AppRecharge {
  const AppRecharge({
    required this.id,
    required this.amount,
    required this.status,
    required this.statusLabel,
    required this.createdAt,
    this.note = '',
  });

  final int id;
  final double amount;
  final String status;
  final String statusLabel;
  final String createdAt;

  /// 处理备注：待确认说明 / 管理员拒绝原因 / 确认到账金额。
  final String note;

  bool get pending => status == 'pending';

  bool get approved => status == 'approved';

  bool get rejected => status == 'rejected';

  static AppRecharge fromJson(Map<String, dynamic> json) {
    return AppRecharge(
      id: (json['id'] as num?)?.toInt() ?? 0,
      amount: (json['amount'] as num?)?.toDouble() ?? 0,
      status: json['status']?.toString() ?? '',
      statusLabel: json['status_label']?.toString() ?? '',
      createdAt: json['created_at']?.toString() ?? '',
      note: json['note']?.toString() ?? '',
    );
  }
}

/// 钱包数据：账户余额、充值记录与站点充值说明。
class AppWallet {
  const AppWallet({
    required this.balance,
    required this.recharges,
    required this.guide,
  });

  final double balance;
  final List<AppRecharge> recharges;
  final String guide;

  static AppWallet fromJson(Map<String, dynamic> json) {
    final recharges = <AppRecharge>[];
    final raw = json['recharges'];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          recharges.add(AppRecharge.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    return AppWallet(
      balance: (json['balance'] as num?)?.toDouble() ?? 0,
      recharges: recharges,
      guide: json['guide']?.toString() ?? '',
    );
  }
}

/// 余额支付购买结果。
/// 优惠码校验结果：原价、优惠金额与折后价（单位：元）。
class AppCouponQuote {
  const AppCouponQuote({
    required this.code,
    required this.originPrice,
    required this.discount,
    required this.finalPrice,
  });

  final String code;
  final double originPrice;
  final double discount;
  final double finalPrice;
}

class AppPurchaseResult {
  const AppPurchaseResult({
    required this.order,
    required this.balance,
    required this.message,
    required this.expiresOn,
  });

  final AppOrder order;
  final double balance;
  final String message;
  final String expiresOn;
}

/// 单个入口域名的探测结果。
class AppProbeResult {
  const AppProbeResult({
    required this.base,
    required this.ok,
    required this.millis,
    this.error = '',
  });

  /// 归一化后的入口地址，如 https://s.553786.xyz
  final String base;

  /// 健康检查是否返回 200
  final bool ok;

  /// 从发起请求到拿到响应（或失败）的耗时
  final int millis;

  /// 失败原因（ok 为 true 时为空）
  final String error;

  String get host => Uri.tryParse(base)?.host ?? base;

  String get statusText {
    if (ok) {
      return '${millis}ms';
    }
    return error.isEmpty ? '不可用' : error;
  }
}

/// 客户端登录态与账号数据管理。
class AppAuth extends ChangeNotifier {
  AppAuth._();

  static final AppAuth instance = AppAuth._();

  static const String defaultBaseUrl = 'https://s.553786.xyz';

  /// 入口域名有序备选：主站优先，同根子域次之，异根最后。
  ///
  /// 仅网络层失败（连接失败 / 超时 / 无法解析）时按序切换；
  /// 认证与业务错误（401/403/4xx 业务码）绝不切换，避免登录态被误刷。
  static const List<String> defaultBaseUrls = <String>[
    'https://s.553786.xyz',
    'https://s2.553786.xyz',
    'https://s3.553786.xyz',
    'https://s4.335780.xyz',
  ];

  static const String _kToken = 'app_client_token';
  static const String _kTicket = 'app_client_ticket';
  static const String _kBase = 'app_client_base';

  /// 用户锁定的入口域名。写入后所有请求固定走它，不再自动择优或轮换。
  static const String _kPreferred = 'app_preferred_base';
  static const String _kNoRotate = 'appNoRotate';
  static const String _kAccount = 'app_client_account';

  /// 连接超时：主站被静默丢包时，5s 内即进入同址快重试与备选域。
  static const Duration _kConnectTimeout = Duration(seconds: 5);

  /// 读超时：服务端偶发卡顿时不至于让用户长时间转圈。
  static const Duration _kReceiveTimeout = Duration(seconds: 20);

  /// 快重试 / 备选域的超时，进一步压缩切换耗时。
  static const Duration _kQuickTimeout = Duration(seconds: 4);

  /// 复用 Dio 与底层 HttpClient，避免每次请求重新做 TCP/TLS 握手。
  Dio? _cachedDio;
  String _cachedDioBase = '';

  /// 入口择优是否正在进行，避免登录页与首页重复并发探测。
  bool _warming = false;

  String _baseUrl = defaultBaseUrl;

  /// 用户锁定的入口域名；null/空表示自动模式。
  String? _preferredBase;

  /// 本次会话中用户手选过入口（不影响磁盘上的锁定值）。
  bool _sessionPinned = false;
  String? _token;
  String? _ticket;
  AppAccountData? _account;
  bool _restored = false;

  /// 上次登录时被强制退出的设备（仅本次登录内有效，用于提示）。
  List<AppDeviceInfo> _lastKickedDevices = const [];

  /// 被服务端踢下线的原因，登录页展示一次后清空。
  String _loginNotice = '';

  String get baseUrl => _baseUrl;

  /// 用户锁定的入口域名（空表示自动模式）。
  String? get preferredBase => _preferredBase;

  /// 是否处于锁定入口状态：本次手选过，或已设定锁定域名。
  bool get _locked {
    if (_sessionPinned) {
      return true;
    }
    final preferred = _preferredBase;
    return preferred != null && preferred.trim().isNotEmpty;
  }

  String? get token => _token;

  String? get ticket => _ticket;

  AppAccountData? get account => _account;

  /// 本次登录是否强制退出了其他设备。
  List<AppDeviceInfo> get lastKickedDevices => _lastKickedDevices;

  /// 取走并清空待展示的登录页提示（设备被踢、强制下线等）。
  String consumeLoginNotice() {
    final value = _loginNotice;
    _loginNotice = '';
    return value;
  }

  void setLoginNotice(String value) {
    _loginNotice = value.trim();
  }

  AppSubscription? get subscription => _account?.primary;

  bool get loggedIn => (_token?.isNotEmpty ?? false) && _account != null;

  bool get restored => _restored;

  /// 续费/管理页地址：带短效 ticket，打开即为已登录状态。
  String? get renewalUrl {
    if ((_ticket?.isEmpty ?? true)) {
      return null;
    }
    return '$_baseUrl/app/auto-login?ticket=$_ticket&next=/dashboard';
  }

  /// 购买套餐页地址：带短效 ticket 免密进入站点套餐列表。
  String? get purchaseUrl {
    if ((_ticket?.isEmpty ?? true)) {
      return null;
    }
    return '$_baseUrl/app/auto-login?ticket=$_ticket&next=/plans';
  }

  Dio _dio() {
    // 同一入口复用同一个 Dio（含连接池），避免每次请求重做 TCP/TLS 握手；
    // 入口切换后按新地址重建。
    final cached = _cachedDio;
    if (cached != null && _cachedDioBase == _baseUrl) {
      return cached;
    }
    final dio = Dio(
      BaseOptions(
        baseUrl: _baseUrl,
        // 首个请求的连接超时压到 5s：主站被静默丢包时，能在 5s 内
        // 进入同址快重试（4s），最坏 9s 落到备选域名。
        connectTimeout: _kConnectTimeout,
        receiveTimeout: _kReceiveTimeout,
        headers: {'Accept': 'application/json'},
        validateStatus: (status) => status != null && status < 500,
      ),
    );
    // 每个请求都带上设备身份，供服务端做「套餐同时在线设备数」限制与
    // 会话心跳（服务端按 last_seen 判断设备是否仍占名额）。
    dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          try {
            final device = await DeviceIdentity.load();
            options.headers['X-Device-Id'] = device.id;
            options.headers['X-Device-Platform'] = device.platform;
            options.headers['X-Device-Name'] = device.name;
          } catch (_) {
            // 取不到设备信息时不阻塞业务请求，由服务端按老客户端放行。
          }
          handler.next(options);
        },
      ),
    );
    // 站点接口固定直连：App 内的 HttpClient 全局被 HttpOverrides 接管，
    // 代理运行时会把请求塞进本机 mixedPort；一旦节点失效，登录也会被拖死。
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        final client = HttpClient()
          ..connectionTimeout = _kConnectTimeout;
        client.findProxy = (_) => 'DIRECT';
        return client;
      },
    );
    dio.interceptors.add(
      InterceptorsWrapper(
        // 任一地址成功即记录为首选，下次请求与冷启动优先走它。
        onResponse: (response, handler) {
          final used = response.requestOptions.baseUrl;
          if (used.isNotEmpty) {
            unawaited(_rememberBase(used));
          }
          handler.next(response);
        },
        onError: (error, handler) async {
          // 轮换重试内部发起的请求带此标记：失败必须直接抛回外层循环，
          // 否则会再次进入本拦截器，形成重复轮换甚至递归。
          if (error.requestOptions.extra[_kNoRotate] == true) {
            handler.next(error);
            return;
          }
          // 只看网络层失败。5xx 已被 validateStatus 拦在 500 之下，
          // 走到这里的 badResponse 属于域名可达但接口异常，换域无益。
          bool networkFailure(DioException e) =>
              e.type == DioExceptionType.connectionError ||
              e.type == DioExceptionType.connectionTimeout ||
              e.type == DioExceptionType.receiveTimeout ||
              e.type == DioExceptionType.sendTimeout;

          if (!networkFailure(error)) {
            handler.next(error);
            return;
          }

          final current = _normalizeBase(error.requestOptions.baseUrl);
          final tried = <String>{current};

          // 第一步：同地址快速重试一次，应对瞬时抖动（超时压到 4s）。
          try {
            final retryOptions = error.requestOptions.copyWith(
              connectTimeout: _kQuickTimeout,
              receiveTimeout: _kQuickTimeout,
              sendTimeout: _kQuickTimeout,
              extra: {
                ...error.requestOptions.extra,
                _kNoRotate: true,
                'appTriedBase': tried.toList(),
              },
            );
            final response = await dio.fetch<dynamic>(retryOptions);
            handler.resolve(response);
            return;
          } on DioException catch (e) {
            if (!networkFailure(e)) {
              handler.next(e);
              return;
            }
          } catch (_) {
            // 同一地址也失败：直接抛出，由失败页提示
          }

          // 第二步不再自动换域：重试永远留在当前入口。
          // 悄悄跳到别的域名会让用户看到「莫名换域」，也掩盖了真实故障；
          // 换服务器交给用户在失败页手动「切换入口」。
          handler.next(error);
        },
      ),
    );
    _cachedDio = dio;
    _cachedDioBase = _baseUrl;
    return dio;
  }

  /// 入口探测：对单个域名做一次 /api/app/health 健康检查。
  Future<AppProbeResult> probeBase(String value) async {
    final base = _normalizeBase(value);
    final watch = Stopwatch()..start();
    Dio? probe;
    try {
      probe = Dio(
        BaseOptions(
          baseUrl: base,
          connectTimeout: _kQuickTimeout,
          receiveTimeout: _kQuickTimeout,
          validateStatus: (status) => status != null && status < 500,
        ),
      );
      probe.httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () {
          final client = HttpClient()..connectionTimeout = _kQuickTimeout;
          client.findProxy = (_) => 'DIRECT';
          return client;
        },
      );
      final response = await probe.get<dynamic>('/api/app/health');
      final ms = watch.elapsedMilliseconds;
      if (response.statusCode == 200) {
        return AppProbeResult(base: base, ok: true, millis: ms);
      }
      return AppProbeResult(
        base: base,
        ok: false,
        millis: ms,
        error: 'HTTP ${response.statusCode}',
      );
    } catch (e) {
      String reason = '失败';
      if (e is DioException) {
        switch (e.type) {
          case DioExceptionType.connectionTimeout:
          case DioExceptionType.receiveTimeout:
          case DioExceptionType.sendTimeout:
            reason = '超时';
            break;
          case DioExceptionType.connectionError:
            reason = '不可达';
            break;
          case DioExceptionType.badCertificate:
            reason = '证书错误';
            break;
          default:
            reason = '失败';
        }
      }
      return AppProbeResult(
        base: base,
        ok: false,
        millis: watch.elapsedMilliseconds,
        error: reason,
      );
    } finally {
      probe?.close(force: true);
    }
  }

  /// 并发探测全部内置入口，可用者在前、按耗时升序。
  Future<List<AppProbeResult>> probeAll({List<String>? bases}) async {
    final targets = bases ?? defaultBaseUrls;
    final list = await Future.wait(targets.map(probeBase));
    list.sort((a, b) {
      if (a.ok != b.ok) {
        return a.ok ? -1 : 1;
      }
      return a.millis.compareTo(b.millis);
    });
    return list;
  }

  /// 入口自动择优：仅在「自动模式」下生效。
  ///
  /// 用户锁定入口（手选或设定默认域名）后这里完全不动 baseUrl，
  /// 否则会出现登录后域名莫名跳到 s2 的问题。
  ///
  /// 自动模式下先看默认主域名：s 与 s2 是同一台服务器，探测耗时的
  /// 毫秒差异纯属抖动，按「最快」取会随机落到 s2。因此默认域名可用时
  /// 一律保持默认域名，只有它不可用时才退到最快可用入口。
  Future<void> warmup() async {
    if (_warming || _locked) {
      return;
    }
    _warming = true;
    try {
      final probes = await probeAll();
      final alive = probes.where((e) => e.ok).toList();
      if (alive.isEmpty) {
        return;
      }
      final defaultNorm = _normalizeBase(defaultBaseUrl);
      final defaultAlive = alive.any(
        (e) => _normalizeBase(e.base) == defaultNorm,
      );
      if (defaultAlive) {
        await _rememberBase(defaultNorm);
        return;
      }
      final best = _normalizeBase(alive.first.base);
      if (best.isNotEmpty) {
        await _rememberBase(best);
      }
    } catch (_) {
      // 择优失败不影响正常登录流程，走原有轮换逻辑
    } finally {
      _warming = false;
    }
  }


  /// 记住当前可用的入口地址：锁定入口时不改写。
  Future<void> _rememberBase(String value) async {
    if (_locked) {
      return;
    }
    final normalized = _normalizeBase(value);
    if (normalized.isEmpty || normalized == _baseUrl) {
      return;
    }
    _baseUrl = normalized;
    try {
      final prefs = await preferences.sharedPreferencesCompleter.future;
      await prefs?.setString(_kBase, normalized);
    } catch (_) {
      // 落盘失败只影响下次冷启动的首选，不影响本次会话
    }
    notifyListeners();
  }

  /// 判断某个 host 是否属于本站入口。
  ///
  /// 这里必须用全量入口（含锁定域名与内置备选），否则锁定后
  /// 旧域名下发的配置会不被认定为本站配置，登出清理会漏。
  bool isSiteHost(String host) {
    if (host.isEmpty) {
      return false;
    }
    final all = <String>[_normalizeBase(_baseUrl)];
    final preferred = _preferredBase;
    if (preferred != null && preferred.trim().isNotEmpty) {
      all.add(_normalizeBase(preferred));
    }
    for (final item in defaultBaseUrls) {
      all.add(_normalizeBase(item));
    }
    for (final item in all) {
      if (Uri.tryParse(item)?.host == host) {
        return true;
      }
    }
    return false;
  }

  /// 选择登录入口。
  ///
  /// [makeDefault] 为 true（默认）时锁定该域名并落盘，冷启动仍用它；
  /// 为 false 时仅本次会话生效，下次启动回到自动模式或既有锁定值。
  /// 锁定后不再自动切换域名，连不通也只提示重试，由用户自行改选。
  Future<void> selectBase(String value, {bool makeDefault = true}) async {
    final normalized = _normalizeBase(value);
    if (normalized.isEmpty) {
      return;
    }
    final changed = normalized != _normalizeBase(_baseUrl);
    _baseUrl = normalized;
    _sessionPinned = true;
    if (makeDefault) {
      _preferredBase = normalized;
    }
    try {
      final prefs = await preferences.sharedPreferencesCompleter.future;
      await prefs?.setString(_kBase, normalized);
      if (makeDefault) {
        await prefs?.setString(_kPreferred, normalized);
      }
    } catch (_) {
      // 落盘失败只影响下次冷启动的首选，不影响本次会话
    }
    if (changed) {
      notifyListeners();
    }
  }

  /// 解除锁定，回到自动模式（内置默认 + 入口择优 + 失败轮换）。
  Future<void> clearPreferredBase() async {
    final changed = _normalizeBase(_baseUrl) != _normalizeBase(defaultBaseUrl);
    _preferredBase = null;
    _sessionPinned = false;
    _baseUrl = defaultBaseUrl;
    try {
      final prefs = await preferences.sharedPreferencesCompleter.future;
      await prefs?.remove(_kPreferred);
      await prefs?.remove(_kBase);
    } catch (_) {
      // 忽略持久化失败
    }
    if (changed) {
      notifyListeners();
    }
  }

  Future<void> restore() async {
    if (_restored) {
      return;
    }
    try {
      final prefs = await preferences.sharedPreferencesCompleter.future;
      final preferred = prefs?.getString(_kPreferred);
      final pinned = (preferred != null && preferred.trim().isNotEmpty)
          ? _normalizeBase(preferred)
          : '';
      _preferredBase = pinned.isEmpty ? null : pinned;
      if (pinned.isNotEmpty) {
        // 锁定域名优先，且清掉曾记录的历史地址，避免旧值干扰。
        _baseUrl = pinned;
        await prefs?.setString(_kBase, pinned);
      } else {
        // 自动模式：始终从内置默认地址起步，'_kBase' 只作为上次使用记录，
        // 不作为首选，否则一次性的手选会被固化成长期行为。
        _baseUrl = defaultBaseUrl;
        final lastUsed = prefs?.getString(_kBase);
        if (lastUsed != null &&
            (lastUsed.trim().isEmpty || lastUsed.contains('39.109.58.56'))) {
          await prefs?.remove(_kBase);
        }
      }
      _token = await _restoreToken(prefs);
      _ticket = prefs?.getString(_kTicket);
      final raw = prefs?.getString(_kAccount);
      if (raw != null && raw.isNotEmpty) {
        final decoded = json.decode(raw);
        if (decoded is Map) {
          _account = AppAccountData.fromJson(
            Map<String, dynamic>.from(decoded),
          );
        }
      }
    } catch (e) {
      commonPrint.debug('AppAuth restore failed: $e');
    }
    _restored = true;
    notifyListeners();
  }

  /// 兼容旧调用：等价于「锁定该域名」。
  Future<void> setBaseUrl(String value) => selectBase(value);

  /// 切换入口（登录超时 / 配置下发失败时由用户主动选择）。
  ///
  /// 只对本次会话生效，不写死为下次启动的默认入口；切换后所有请求与
  /// 订阅下发链接都走新入口。下次冷启动仍回到自动模式或既有锁定值。
  Future<void> switchEntry(String value) =>
      selectBase(value, makeDefault: false);
  /// 逐层诊断：DNS 解析 → TCP 连接 → HTTPS 接口，便于定位连不上的原因。
  Future<List<String>> diagnose() async {
    final lines = <String>[];
    final uri = Uri.tryParse(_baseUrl);
    final host = uri?.host ?? '';
    final scheme = uri?.scheme ?? 'https';
    final port = uri?.port ?? (scheme == 'https' ? 443 : 80);
    lines.add('服务器：$_baseUrl');
    if (host.isEmpty) {
      lines.add('地址解析：失败，服务器地址格式不正确');
      return lines;
    }
    final stopwatch = Stopwatch()..start();
    var dnsOk = false;
    try {
      final addresses = await InternetAddress.lookup(host)
          .timeout(const Duration(seconds: 6));
      final list = addresses.map((e) => e.address).toSet().join(', ');
      lines.add('DNS 解析：正常（$list，${stopwatch.elapsedMilliseconds}ms）');
      dnsOk = true;
    } catch (e) {
      lines.add('DNS 解析：失败（$e）');
    }
    stopwatch
      ..reset()
      ..start();
    if (dnsOk) {
      try {
        final socket = await Socket.connect(
          host,
          port,
          timeout: const Duration(seconds: 6),
        );
        socket.destroy();
        lines.add('TCP $port：可连接（${stopwatch.elapsedMilliseconds}ms）');
      } catch (e) {
        lines.add('TCP $port：失败（$e）');
      }
    }
    try {
      final response = await _dio().get<dynamic>('/api/app/health');
      lines.add('HTTPS 接口：HTTP ${response.statusCode}');
    } on DioException catch (e) {
      lines.add('HTTPS 接口：失败（${_dioMessage(e)}）');
    }
    return lines;
  }

  /// 探测服务器是否可用，返回站点名称。

  /// GET 请求：对秒级连接类失败自动重试一次，降低切换网络/瞬时抖动导致的整页加载失败。
  Future<Response<dynamic>> _getWithRetry(
    String path, {
    Map<String, String>? headers,
  }) async {
    Future<Response<dynamic>> send() => _dio().get<dynamic>(
      path,
      options: headers == null ? null : Options(headers: headers),
    );
    try {
      return await send();
    } on DioException catch (error) {
      if (!_isRetryableConnectError(error)) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 350));
      return send();
    }
  }

  /// 是否属于可立即重试一次连接类错误（不含各类超时）。
  bool _isRetryableConnectError(DioException error) {
    switch (error.type) {
      case DioExceptionType.connectionError:
        return true;
      case DioExceptionType.unknown:
        final inner = error.error;
        return inner is SocketException || inner is HttpException;
      default:
        return false;
    }
  }

  Future<String?> health() async {
    try {
      final response = await _dio().get<dynamic>('/api/app/health');
      final body = response.data;
      if (body is Map && body['ok'] == true) {
        return body['site']?.toString() ?? '';
      }
    } catch (_) {
      // 探测失败不阻塞登录流程。
    }
    return null;
  }

  Future<void> login({
    required String account,
    required String password,
    bool forceDevice = false,
  }) async {
    final device = await DeviceIdentity.load();
    Future<Response<dynamic>> send() => _dio().post<dynamic>(
      '/api/app/login',
      data: {
        'email': account.trim(),
        'password': password,
        'device_id': device.id,
        'platform': device.platform,
        'device_name': device.name,
        if (forceDevice) 'force_device': true,
      },
    );
    try {
      Response<dynamic> response;
      try {
        response = await send();
      } on DioException catch (error) {
        // 仅对「秒级失败」的连接类错误补一次重试（如切换网络瞬间被重置）；
        // 超时类不再叠加重试，避免用户对着转圈越等越久。
        if (!_isRetryableConnectError(error)) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 350));
        response = await send();
      }
      final body = response.data;
      if (body is! Map) {
        throw AppApiException('服务器返回异常');
      }
      final data = Map<String, dynamic>.from(body);
      if (data['ok'] != true) {
        final code = data['code']?.toString() ?? '';
        final message = data['error']?.toString() ?? '登录失败';
        if (code == 'DEVICE_LIMIT') {
          final devices = <AppDeviceInfo>[];
          final rawDevices = data['devices'];
          if (rawDevices is List) {
            for (final item in rawDevices) {
              devices.add(AppDeviceInfo.fromJson(item));
            }
          }
          throw AppDeviceLimitException(
            message,
            limit: (data['limit'] as num?)?.toInt() ?? 0,
            onlineCount:
                (data['online_count'] as num?)?.toInt() ?? devices.length,
            planName: data['plan_name']?.toString() ?? '',
            devices: devices,
            canForce: data['can_force'] != false,
          );
        }
        throw AppApiException(
          message,
          code: code,
          retryAfter: (data['retry_after'] as num?)?.toInt() ?? 0,
          remaining: (data['remaining'] as num?)?.toInt() ?? -1,
        );
      }
      final kicked = <AppDeviceInfo>[];
      final rawKicked = data['kicked_devices'];
      if (rawKicked is List) {
        for (final item in rawKicked) {
          kicked.add(AppDeviceInfo.fromJson(item));
        }
      }
      _lastKickedDevices = kicked;
      _loginNotice = '';
      _token = data['token']?.toString();
      _ticket = data['web_ticket']?.toString();
      _account = AppAccountData.fromJson(data);
      await _persist();
      notifyListeners();
    } on DioException catch (e) {
      throw AppApiException(_dioMessage(e));
    }
  }

  /// 发送注册验证码。返回 null 表示发送成功，否则返回错误文案。
  Future<String?> sendRegisterCode(String email) async {
    try {
      final response = await _dio().post<dynamic>(
        '/api/app/register/send-code',
        data: {'email': email.trim().toLowerCase()},
      );
      final body = response.data;
      if (body is Map && body['ok'] == true) {
        return null;
      }
      return (body is Map ? body['error']?.toString() : null) ?? '验证码发送失败';
    } on DioException catch (e) {
      return _dioMessage(e);
    }
  }

  /// 发送找回密码验证码。返回 null 表示发送成功，否则返回错误文案。
  ///
  /// 服务端对不存在的邮箱也返回成功，避免被用来探测账号是否注册。
  Future<String?> sendPasswordResetCode(String email) async {
    try {
      final response = await _dio().post<dynamic>(
        '/api/app/forgot/send-code',
        data: {'email': email.trim().toLowerCase()},
      );
      final body = response.data;
      if (body is Map && body['ok'] == true) {
        return null;
      }
      return (body is Map ? body['error']?.toString() : null) ?? '验证码发送失败';
    } on DioException catch (e) {
      return _dioMessage(e);
    }
  }

  /// 用邮箱验证码重置密码；成功后所有旧登录态失效，需要重新登录。
  Future<void> resetPassword({
    required String email,
    required String code,
    required String password,
  }) async {
    try {
      final response = await _dio().post<dynamic>(
        '/api/app/forgot/reset',
        data: {
          'email': email.trim().toLowerCase(),
          'code': code.trim(),
          'password': password,
        },
      );
      final body = response.data;
      if (body is! Map) {
        throw AppApiException('服务器返回异常');
      }
      if (body['ok'] != true) {
        throw AppApiException(body['error']?.toString() ?? '重置失败，请稍后重试');
      }
    } on DioException catch (e) {
      throw AppApiException(_dioMessage(e));
    }
  }

  /// App 内注册，成功后直接写入登录态并通知界面切换。
  Future<void> register({
    required String email,
    required String password,
    String code = '',
  }) async {
    try {
      final device = await DeviceIdentity.load();
      final response = await _dio().post<dynamic>(
        '/api/app/register',
        data: {
          'email': email.trim().toLowerCase(),
          'password': password,
          'code': code.trim(),
          'device_id': device.id,
          'platform': device.platform,
          'device_name': device.name,
        },
      );
      final body = response.data;
      if (body is! Map) {
        throw AppApiException('服务器返回异常');
      }
      final data = Map<String, dynamic>.from(body);
      if (data['ok'] != true) {
        throw AppApiException(data['error']?.toString() ?? '注册失败');
      }
      _token = data['token']?.toString();
      _ticket = data['web_ticket']?.toString();
      _account = AppAccountData.fromJson(data);
      await _persist();
      notifyListeners();
    } on DioException catch (e) {
      throw AppApiException(_dioMessage(e));
    }
  }

  /// 套餐中心数据：套餐列表、我的订单、付款说明与余额。
  /// 客户端公告：无需登录即可读取，供首页「公告」入口与公告页使用。
  Future<AppNotice> fetchNotice() async {
    try {
      final response = await _dio().get<dynamic>('/api/app/notice');
      final body = response.data;
      if (body is! Map) {
        throw AppApiException('服务器返回数据异常');
      }
      final data = Map<String, dynamic>.from(body);
      if (data['ok'] != true) {
        throw AppApiException(data['error']?.toString() ?? '加载公告失败，请稍后重试');
      }
      return AppNotice.fromJson(data);
    } on DioException catch (e) {
      throw AppApiException(_dioMessage(e));
    }
  }

  Future<AppShopData> fetchShop() async {
    final token = _token;
    if (token == null || token.isEmpty) {
      throw AppApiException('登录已失效，请重新登录');
    }
    try {
      final response = await _getWithRetry(
        '/api/app/shop',
        headers: {'Authorization': 'Bearer $token'},
      );
      final body = response.data;
      if (body is! Map) {
        throw AppApiException('服务器返回数据异常');
      }
      final data = Map<String, dynamic>.from(body);
      if (data['ok'] != true) {
        throw AppApiException(data['error']?.toString() ?? '加载失败，请稍后重试');
      }
      return AppShopData.fromJson(data);
    } on DioException catch (e) {
      throw AppApiException(_dioMessage(e));
    }
  }

  /// 钱包数据：账户余额、充值记录与站点充值说明。
  Future<AppWallet> fetchWallet() async {
    final token = _token;
    if (token == null || token.isEmpty) {
      throw AppApiException('登录已失效，请重新登录');
    }
    try {
      final response = await _getWithRetry(
        '/api/app/wallet',
        headers: {'Authorization': 'Bearer $token'},
      );
      final body = response.data;
      if (body is! Map) {
        throw AppApiException('服务器返回数据异常');
      }
      final data = Map<String, dynamic>.from(body);
      if (data['ok'] != true) {
        throw AppApiException(data['error']?.toString() ?? '加载失败，请稍后重试');
      }
      return AppWallet.fromJson(data);
    } on DioException catch (e) {
      throw AppApiException(_dioMessage(e));
    }
  }

  /// 提交支付宝口令红包密码：服务端建待确认充值单并邮件提醒管理员。
  Future<AppRecharge> submitRecharge(String alipayCode) async {
    final token = _token;
    if (token == null || token.isEmpty) {
      throw AppApiException('登录已失效，请重新登录');
    }
    try {
      final response = await _dio().post<dynamic>(
        '/api/app/recharge',
        data: {'alipay_code': alipayCode},
        options: Options(headers: {'Authorization': 'Bearer $token'}),
      );
      final body = response.data;
      if (body is! Map) {
        throw AppApiException('服务器返回数据异常');
      }
      final data = Map<String, dynamic>.from(body);
      if (data['ok'] != true) {
        throw AppApiException(data['error']?.toString() ?? '提交失败，请稍后重试');
      }
      final raw = data['recharge'];
      return raw is Map
          ? AppRecharge.fromJson(Map<String, dynamic>.from(raw))
          : const AppRecharge(
              id: 0,
              amount: 0,
              status: 'pending',
              statusLabel: '待确认到账',
              createdAt: '',
            );
    } on DioException catch (e) {
      throw AppApiException(_dioMessage(e));
    }
  }

  /// 校验优惠码并返回折后价，无效时抛出 [AppApiException]。
  Future<AppCouponQuote> checkCoupon({
    required int planId,
    required String code,
  }) async {
    final token = _token;
    if (token == null || token.isEmpty) {
      throw AppApiException('登录已失效，请重新登录');
    }
    try {
      final response = await _dio().post<dynamic>(
        '/api/app/coupon/check',
        data: {'plan_id': planId, 'coupon_code': code},
        options: Options(headers: {'Authorization': 'Bearer $token'}),
      );
      final body = response.data;
      if (body is! Map) {
        throw AppApiException('服务器返回数据异常');
      }
      final data = Map<String, dynamic>.from(body);
      if (data['ok'] != true) {
        throw AppApiException(data['error']?.toString() ?? '优惠码无效');
      }
      return AppCouponQuote(
        code: data['code']?.toString() ?? code,
        originPrice: (data['origin_price'] as num?)?.toDouble() ?? 0,
        discount: (data['discount'] as num?)?.toDouble() ?? 0,
        finalPrice: (data['final_price'] as num?)?.toDouble() ?? 0,
      );
    } on DioException catch (e) {
      throw AppApiException(_dioMessage(e));
    }
  }

  /// 余额支付购买套餐：服务端扣余额、建链并自动开通订阅。
  Future<AppPurchaseResult> purchaseWithBalance(
    int planId, {
    String couponCode = '',
  }) async {
    final token = _token;
    if (token == null || token.isEmpty) {
      throw AppApiException('登录已失效，请重新登录');
    }
    try {
      final response = await _dio().post<dynamic>(
        '/api/app/purchase',
        data: {
          'plan_id': planId,
          if (couponCode.trim().isNotEmpty) 'coupon_code': couponCode.trim(),
        },
        options: Options(headers: {'Authorization': 'Bearer $token'}),
      );
      final body = response.data;
      if (body is! Map) {
        throw AppApiException('服务器返回数据异常');
      }
      final data = Map<String, dynamic>.from(body);
      if (data['ok'] != true) {
        throw AppPurchaseException(
          data['error']?.toString() ?? '下单失败，请稍后重试',
          shortfall: (data['shortfall'] as num?)?.toDouble() ?? 0,
          needRecharge: data['need_recharge'] == true,
        );
      }
      final rawOrder = data['order'];
      return AppPurchaseResult(
        order: rawOrder is Map
            ? AppOrder.fromJson(Map<String, dynamic>.from(rawOrder))
            : const AppOrder(
                id: 0,
                planName: '',
                amount: 0,
                status: 'approved',
                statusLabel: '已开通',
                alipayCode: '',
                createdAt: '',
                canClaim: false,
              ),
        balance: (data['balance'] as num?)?.toDouble() ?? 0,
        message: data['message']?.toString() ?? '购买成功，订阅已开通',
        expiresOn: data['expires_on']?.toString() ?? '',
      );
    } on DioException catch (e) {
      throw AppApiException(_dioMessage(e));
    }
  }

  /// 余额支付续费：延长当前订阅到期日，余额不足抛出 AppPurchaseException。
  Future<AppPurchaseResult> renewWithBalance({int? allocationId}) async {
    final token = _token;
    if (token == null || token.isEmpty) {
      throw AppApiException('登录已失效，请重新登录');
    }
    try {
      final response = await _dio().post<dynamic>(
        '/api/app/renew',
        data: {'allocation_id': allocationId ?? 0},
        options: Options(headers: {'Authorization': 'Bearer $token'}),
      );
      final body = response.data;
      if (body is! Map) {
        throw AppApiException('服务器返回数据异常');
      }
      final data = Map<String, dynamic>.from(body);
      if (data['ok'] != true) {
        throw AppPurchaseException(
          data['error']?.toString() ?? '续费失败，请稍后重试',
          shortfall: (data['shortfall'] as num?)?.toDouble() ?? 0,
          needRecharge: data['need_recharge'] == true,
        );
      }
      final rawOrder = data['order'];
      return AppPurchaseResult(
        order: rawOrder is Map
            ? AppOrder.fromJson(Map<String, dynamic>.from(rawOrder))
            : const AppOrder(
                id: 0,
                planName: '',
                amount: 0,
                status: 'approved',
                statusLabel: '已开通',
                alipayCode: '',
                createdAt: '',
                canClaim: false,
              ),
        balance: (data['balance'] as num?)?.toDouble() ?? 0,
        message: data['message']?.toString() ?? '续费成功',
        expiresOn: data['expires_on']?.toString() ?? '',
      );
    } on DioException catch (e) {
      throw AppApiException(_dioMessage(e));
    }
  }

  /// 创建支付宝口令订单；[alipayCode] 为空表示先建单、稍后再补口令。
  Future<AppOrder> submitOrder({required int planId, String alipayCode = ''}) {
    return _shopOrder('/api/app/orders', {
      'plan_id': planId,
      'alipay_code': alipayCode,
    });
  }

  /// 给已有待确认订单补交支付宝口令，提交后立即提醒管理员。
  Future<AppOrder> claimOrder({
    required int orderId,
    required String alipayCode,
  }) {
    return _shopOrder('/api/app/orders/$orderId/claim', {
      'alipay_code': alipayCode,
    });
  }

  Future<AppOrder> _shopOrder(String path, Map<String, dynamic> payload) async {
    final token = _token;
    if (token == null || token.isEmpty) {
      throw AppApiException('登录已失效，请重新登录');
    }
    try {
      final response = await _dio().post<dynamic>(
        path,
        data: payload,
        options: Options(headers: {'Authorization': 'Bearer $token'}),
      );
      final body = response.data;
      if (body is Map && body['ok'] == true && body['order'] is Map) {
        return AppOrder.fromJson(
          Map<String, dynamic>.from(body['order'] as Map),
        );
      }
      final message = body is Map ? body['error']?.toString() : null;
      throw AppApiException(message ?? '提交失败，请稍后重试');
    } on DioException catch (e) {
      throw AppApiException(_dioMessage(e));
    }
  }

  /// 刷新账号数据。返回 false 表示登录态已失效。
  Future<bool> refresh() async {
    final token = _token;
    if (token == null || token.isEmpty) {
      commonPrint.warn('AppAuth refresh: empty token, treat as logged out');
      return false;
    }
    try {
      final response = await _dio().get<dynamic>(
        '/api/app/profile',
        options: Options(headers: {'Authorization': 'Bearer $token'}),
      );
      // 请求飞行期间用户可能已退出登录或切换账号：旧响应必须丢弃，
      // 否则会把已经清掉的登录态重新写回，表现为“退出登录退不出来”。
      if (_token != token) {
        commonPrint.warn('AppAuth refresh: token changed during request');
        return false;
      }
      if (response.statusCode == 401) {
        // 被服务端判定设备超限踢下线时，登录页需要明确告知原因。
        final raw = response.data;
        if (raw is Map && raw['code']?.toString() == 'DEVICE_KICKED') {
          final text = raw['error']?.toString().trim() ?? '';
          _loginNotice = text.isEmpty
              ? '该账号已在其他设备上登录，当前设备已被迫下线，请重新登录'
              : '$text（当前设备已被迫下线，请重新登录）';
        }
        commonPrint.warn(
          'AppAuth refresh: 401 status, code=${response.data is Map ? (response.data as Map)['code'] : 'n/a'}',
        );
        return false;
      }
      final body = response.data;
      if (body is! Map) {
        return true;
      }
      final data = Map<String, dynamic>.from(body);
      if (data['ok'] != true) {
        return true;
      }
      _account = AppAccountData.fromJson(data);
      final ticket = data['web_ticket']?.toString();
      if (ticket != null && ticket.isNotEmpty) {
        _ticket = ticket;
      }
      if (_token != token) {
        return false;
      }
      await _persist();
      if (_token != token) {
        return false;
      }
      notifyListeners();
      return true;
    } on DioException {
      // 网络异常不代表登录失效，保留本地登录态。
      return true;
    }
  }

  /// 仅供测试：直接注入内存登录态，避免依赖本地存储初始化。
  void debugLoad({
    String token = 'debug-token',
    String ticket = 'debug-ticket',
    Map<String, dynamic>? accountJson,
    String? baseUrl,
  }) {
    if (baseUrl != null && baseUrl.trim().isNotEmpty) {
      // 测试注入，不落盘（避免测试环境依赖 path_provider）。
      _baseUrl = _normalizeBase(baseUrl);
    }
    _token = token;
    _ticket = ticket;
    _account = accountJson == null
        ? null
        : AppAccountData.fromJson(accountJson);
    _restored = true;
    notifyListeners();
  }

  /// 设备心跳：把本机标记为「在线」（服务端按最近 5 分钟活动判定）。
  ///
  /// 设备标识与登录、/api/app/profile 完全同源（同一份 DeviceIdentity），
  /// 不另生成 ID，避免后台出现幽灵设备。网络异常向上抛出，由调度层静默退避。
  Future<HeartbeatResult> heartbeat() async {
    final token = _token;
    if (token == null || token.isEmpty) {
      return const HeartbeatResult(statusCode: 401, code: 'NO_TOKEN');
    }
    final device = await DeviceIdentity.load();
    final response = await _dio()
        .post<dynamic>(
          '/api/app/heartbeat',
          options: Options(
            headers: {
              'Authorization': 'Bearer $token',
              'X-Device-Id': device.id,
              'X-Device-Platform': device.platform,
              'X-Device-Name': device.name,
            },
            receiveTimeout: const Duration(seconds: 10),
            sendTimeout: const Duration(seconds: 10),
          ),
        )
        .timeout(const Duration(seconds: 10));
    final raw = response.data;
    final data = raw is Map
        ? Map<String, dynamic>.from(raw)
        : const <String, dynamic>{};
    final statusCode = response.statusCode ?? 0;
    return HeartbeatResult(
      ok: statusCode >= 200 && statusCode < 300 && data['ok'] == true,
      online: data['online'] == true,
      limit: (data['limit'] as num?)?.toInt() ?? 0,
      onlineDevices: (data['online_devices'] as num?)?.toInt() ?? 0,
      usedDevices: (data['used_devices'] as num?)?.toInt() ?? 0,
      statusCode: statusCode,
      code: data['code']?.toString() ?? '',
      message: data['error']?.toString() ?? '',
    );
  }

  /// 被服务端踢下线 / 超出设备名额时清理本地登录态，并给登录页留一条提示。
  /// 与 [logout] 的区别：不再请求 /api/app/logout（服务端已不认本机会话）。
  Future<void> forceLogout(String notice, {String reason = 'unknown'}) async {
    commonPrint.warn('AppAuth forceLogout: reason=$reason notice=$notice');
    final text = notice.trim();
    if (text.isNotEmpty) {
      _loginNotice = text;
    }
    _token = null;
    _ticket = null;
    _account = null;
    notifyListeners();

    try {
      var prefs = await preferences.sharedPreferencesCompleter.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () => null,
      );
      // 首次超时说明 prefs 初始化偏慢，再给一次机会：
      // 磁盘上的 token 若没清掉，下次冷启动会带着旧 token 再次被踢，
      // 表现为「每次打开都被登出」且无法自愈。
      prefs ??= await preferences.sharedPreferencesCompleter.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => null,
      );
      if (prefs == null) {
        commonPrint.warn(
          'AppAuth forceLogout: prefs unavailable, token may remain on disk',
        );
        return;
      }
      await TokenVault.clear();
      for (final key in const [_kToken, _kTicket, _kAccount]) {
        try {
          await prefs.remove(key).timeout(const Duration(seconds: 2));
        } catch (e) {
          commonPrint.warn('AppAuth forceLogout remove $key failed: $e');
        }
      }
    } catch (e) {
      commonPrint.warn('AppAuth forceLogout persist failed: $e');
    }
  }

  Future<void> logout({String reason = 'manual'}) async {
    commonPrint.warn('AppAuth logout: reason=$reason');
    // 先通知服务端释放本机占用的设备名额；失败不阻塞本地退出。
    final token = _token;
    if (token != null && token.isNotEmpty) {
      unawaited(_releaseServerSession(token));
    }
    // 先清内存登录态并立即通知界面切回登录页，
    // 避免本地存储 IO 异常或卡顿导致界面停留在首页退不出去。
    _token = null;
    _ticket = null;
    _account = null;
    notifyListeners();

    try {
      final prefs = await preferences.sharedPreferencesCompleter.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () => null,
      );
      if (prefs == null) {
        return;
      }
      await TokenVault.clear();
      for (final key in const [_kToken, _kTicket, _kAccount]) {
        try {
          await prefs.remove(key).timeout(const Duration(seconds: 2));
        } catch (e) {
          commonPrint.warn('AppAuth logout remove $key failed: $e');
        }
      }
    } catch (e) {
      commonPrint.warn('AppAuth logout persist failed: $e');
    }
  }

  /// 服务端退出：释放本设备的在线名额。失败只记日志，不影响本地退出。
  Future<void> _releaseServerSession(String token) async {
    try {
      final device = await DeviceIdentity.load();
      await _dio().post<dynamic>(
        '/api/app/logout',
        options: Options(
          headers: {
            'Authorization': 'Bearer $token',
            'X-Device-Id': device.id,
            'X-Device-Platform': device.platform,
            'X-Device-Name': device.name,
          },
        ),
      ).timeout(const Duration(seconds: 6));
    } catch (e) {
      commonPrint.warn('AppAuth server logout failed: $e');
    }
  }

  /// 读取 token：优先 Keystore 加密文件，明文 prefs 作为回退。
  ///
  /// 历史上「加密成功即删除明文」的做法在 Keystore 失效（系统升级、
  /// 备份恢复、部分定制 ROM）时会静默丢失登录态，表现为随机被登出。
  /// 现在改为双写、双读：加密值优先，读不到就回退明文，任一路径可自愈。
  Future<String?> _restoreToken(SharedPreferences? prefs) async {
    final encrypted = await TokenVault.read();
    final legacy = prefs?.getString(_kToken);
    if (encrypted != null && encrypted.isNotEmpty) {
      if (legacy == null || legacy.isEmpty) {
        // 加密值可读但明文缺失（旧版本删除过）：补写明文，保证下次可回退。
        try {
          await prefs?.setString(_kToken, encrypted);
        } catch (e) {
          commonPrint.warn('AppAuth restore backfill plaintext failed: $e');
        }
      }
      return encrypted;
    }
    if (legacy == null || legacy.isEmpty) {
      commonPrint.warn('AppAuth restore: no token in vault or prefs');
      return legacy;
    }
    commonPrint.warn('AppAuth restore: vault miss, fallback to prefs plaintext');
    // 尝试把明文补写回加密存储，失败也不影响本次登录态。
    unawaited(TokenVault.write(legacy).catchError((Object _) => false));
    return legacy;
  }

  Future<void> _persist() async {
    final prefs = await preferences.sharedPreferencesCompleter.future;
    if (prefs == null) {
      return;
    }
    await prefs.setString(_kBase, _baseUrl);
    if (_token != null) {
      // 双写：Keystore 加密值 + prefs 明文。加密值读取失败时由明文兜底，
      // 避免 Keystore 失效导致静默丢登录态（历史问题：随机被登出）。
      try {
        await TokenVault.write(_token!);
      } catch (e) {
        commonPrint.warn('AppAuth persist vault write failed: $e');
      }
      await prefs.setString(_kToken, _token!);
    }
    if (_ticket != null) {
      await prefs.setString(_kTicket, _ticket!);
    }
    if (_account != null) {
      await prefs.setString(_kAccount, json.encode(_account!.toJson()));
    }
  }

  static String _normalizeBase(String value) {
    var base = value.trim();
    if (base.isEmpty) {
      return defaultBaseUrl;
    }
    if (!base.startsWith('http://') && !base.startsWith('https://')) {
      // 未写协议时按 https 处理：Android 9+ 默认拦截明文请求，
      // 补 http:// 会直接表现为“无法连接服务器”。
      base = 'https://$base';
    }
    if (base.startsWith('http://')) {
      final host = Uri.tryParse(base)?.host ?? '';
      // 本站所有入口域名都必须强制 https，手工输入 http 会被系统拦截。
      final siteHosts = <String>{
        '553786.xyz',
        for (final item in defaultBaseUrls) Uri.tryParse(item)?.host ?? '',
      };
      if (siteHosts.contains(host)) {
        base = 'https://${base.substring(7)}';
      }
    }
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    return base;
  }

  String _dioMessage(DioException e) {
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
        return '连接服务器超时，请检查网络或服务器地址（$_baseUrl）';
      case DioExceptionType.connectionError:
        final raw = '${e.error ?? ''}';
        if (raw.contains('Failed host lookup') ||
            raw.contains('nodename nor servname')) {
          return '域名解析失败，请检查手机网络或 DNS 设置';
        }
        if (raw.contains('HandshakeException') ||
            raw.contains('CERTIFICATE_VERIFY_FAILED')) {
          return '证书校验失败，请检查手机系统时间是否正确';
        }
        if (raw.contains('Connection refused')) {
          return '服务器拒绝连接，请检查服务器地址（$_baseUrl）';
        }
        return '无法连接服务器，请检查网络或服务器地址（$_baseUrl）';
      case DioExceptionType.badResponse:
        final data = e.response?.data;
        if (data is Map && data['error'] != null) {
          return data['error'].toString();
        }
        return '服务器返回错误（${e.response?.statusCode ?? '未知'}）';
      default:
        return '网络异常，请稍后重试';
    }
  }
}

/// 字节数转可读文本。
String appFormatBytes(int bytes) {
  if (bytes <= 0) {
    return '0 B';
  }
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var value = bytes.toDouble();
  var index = 0;
  while (value >= 1024 && index < units.length - 1) {
    value /= 1024;
    index++;
  }
  final text = value >= 100
      ? value.toStringAsFixed(0)
      : value.toStringAsFixed(1);
  return '$text ${units[index]}';
}
