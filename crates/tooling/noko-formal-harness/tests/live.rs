mod common;
macro_rules! group_test {
    ($name:ident, $group:literal) => {
        #[test]
        fn $name() {
            noko_formal_harness::live::run_group(&common::workspace(), $group, &common::config())
                .unwrap();
        }
    };
}
group_test!(foundation, "Foundation");
group_test!(common_group, "Common");
group_test!(core, "Core");
group_test!(runtime, "Runtime");
group_test!(agents_protocol, "AgentsProtocol");
group_test!(plugins_gp, "PluginsGP");
group_test!(plugins_swa, "PluginsSWA");
group_test!(services_admission, "ServicesAdmission");
group_test!(services_platform, "ServicesPlatform");
group_test!(plugins_pdf, "PluginsPdf");
group_test!(plugins_apple, "PluginsApple");
group_test!(plugins_storage, "PluginsStorage");
group_test!(plugins_social, "PluginsSocial");
group_test!(plugins_messaging, "PluginsMessaging");
group_test!(plugins_web, "PluginsWeb");
