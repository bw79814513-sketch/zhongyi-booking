// 公开配置：publishable key 本来就是给浏览器用的，所有数据访问都由数据库函数把关
window.BOOKING_CONFIG = {
  supabaseUrl: 'https://fjdoesonldjfihfxpcxn.supabase.co',
  publishableKey: 'sb_publishable_wtrlm0CEQWZTu0Y8uTqWUg_X9cxJsiz',
}
// 演示诊所的公开 key：只能操作 slug = demo 的示范诊所，数据随时可一键重置
window.BOOKING_CONFIG.demoKey = 'zy_demo_renhe_showcase_2026_public'
