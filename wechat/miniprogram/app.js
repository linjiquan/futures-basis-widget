const { createEngine } = require('./lib/engine');
const { createSources } = require('./lib/sources');
const config = require('./config');

App({
  onLaunch() {
    this.getEngine();
  },

  getEngine() {
    if (!this.engine) {
      let sourcesConfig = config;
      if (config.cloudEnv && wx.cloud) {
        try {
          wx.cloud.init({ env: config.cloudEnv });
        } catch (error) {
          console.warn('行情云函数初始化失败，改用直连行情', error);
          sourcesConfig = Object.assign({}, config, { cloudEnv: '' });
        }
      }

      this.engine = createEngine(createSources(wx, sourcesConfig), {
        get: (key) => wx.getStorageSync(key),
        set: (key, value) => wx.setStorageSync(key, value)
      });
    }
    return this.engine;
  }
});
