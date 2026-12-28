# nysc_telescope
망원경 정답 맞히기 — 운영자가 방을 열고, 참가자가 모바일(가로 화면)에서 사진의 번호 1~10번 정답을 입력·제출합니다. 운영자가 요청할 때만 100점 만점으로 채점합니다.

- 운영자: `/admin` (Supabase Auth 단일 계정)
- 참가자: `/c/<토큰>` (운영자 화면의 링크/QR)
- DB: `supabase/schema.sql` (RPC 전용, 정답은 서버에만 저장)
- 배포: Vercel (`public/` 정적 배포, main 푸시 시 자동)
