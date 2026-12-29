fn main() {
    let version = std::env::var("TOKEN").unwrap_or_default();
    println!("cargo:rustc-env=TOKEN={}", version);
    println!("cargo:rerun-if-env-changed=TOKEN");

    // 允许连接的客户端进程名必须与产品名一致（Nexto.exe / NextoDev.exe），
    // 否则非 dev 构建下 Helper 会拒绝本应用的管道连接，
    // 表现为 ERROR_BROKEN_PIPE(109)、ping 失败、TUN 授权失败。
    let client_exe = std::env::var("CLIENT_EXE")
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| "Bettbox.exe".to_string());
    println!("cargo:rustc-env=CLIENT_EXE={}", client_exe);
    println!("cargo:rerun-if-env-changed=CLIENT_EXE");
}
