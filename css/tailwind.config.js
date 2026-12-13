// 收銀頁的樣式設定（顏色跟以前寫在 index.html 裡的一樣）。
// 改了 index.html 的畫面後，要跑 css/build.sh 重新產生 css/app.css。
module.exports = {
  content: { relative: true, files: ['../index.html'] },
  theme: {
    extend: {
      colors: {
        cream: '#faf7f2',
        terracotta: '#d97757',
        'terracotta-dark': '#bf5f40',
        sage: '#5c7c6b',
        ink: '#3d352e',
        muted: '#8c7f73',
        line: '#e8dfd5'
      }
    }
  }
};
