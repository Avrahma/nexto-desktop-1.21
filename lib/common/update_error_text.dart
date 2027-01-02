import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';

/// 把配置更新过程中的异常翻译成用户可读的中文原因。
///
/// 用于自动更新失败后的提示，避免直接把英文异常栈抛给用户。
String describeUpdateFailure(Object error) {
  if (error is DioException) {
    switch (error.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.transformTimeout:
        return '连接超时，请检查网络或代理是否可用';
      case DioExceptionType.badCertificate:
        return '证书校验失败，可在配置中开启跳过证书校验';
      case DioExceptionType.badResponse:
        final code = error.response?.statusCode;
        return code == null ? '服务器返回异常响应' : '服务器返回 HTTP $code';
      case DioExceptionType.cancel:
        return '请求已取消';
      case DioExceptionType.connectionError:
        return '无法连接服务器，请检查网络或订阅地址';
      case DioExceptionType.unknown:
        break;
    }
    final inner = error.error;
    if (inner is SocketException) {
      return '网络连接失败，请检查网络或订阅地址';
    }
    if (inner is HandshakeException) {
      return 'TLS 握手失败，请检查证书或开启跳过证书校验';
    }
    if (inner is TimeoutException) {
      return '连接超时，请检查网络或代理是否可用';
    }
    final message = error.message;
    if (message == null || message.isEmpty) {
      return '网络请求失败';
    }
    return '网络请求失败：$message';
  }
  if (error is SocketException) {
    return '网络连接失败，请检查网络或订阅地址';
  }
  if (error is HandshakeException) {
    return 'TLS 握手失败，请检查证书或开启跳过证书校验';
  }
  if (error is TimeoutException) {
    return '连接超时，请检查网络或代理是否可用';
  }
  if (error is FormatException) {
    return '配置内容格式错误，无法解析';
  }
  if (error is FileSystemException) {
    return '本地文件读写失败，请检查存储权限与剩余空间';
  }
  final text = error.toString();
  if (text.isEmpty) {
    return '未知错误';
  }
  return text.length > 120 ? '${text.substring(0, 120)}…' : text;
}