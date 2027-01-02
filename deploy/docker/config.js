// Docker로 띄울 때 쓰는 웹앱 설정. 브라우저에 공개되는 파일이므로 비밀값을 넣지 않는다.
// RELAY_URL을 비워 두면 웹앱과 같은 주소의 /api/를 쓴다(nginx.conf가 릴레이로 넘긴다).
window.AI_OFFICE_CONFIG = {
  RELAY_URL: "",
  GOOGLE_CLIENT_ID: ""
};
