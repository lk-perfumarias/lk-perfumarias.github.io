# LK Perfumarias

Aplicativo de gestão da loja: vendas, estoque, clientes, financeiro e assistente.

Endereço: https://lk-perfumarias.github.io

- `index.html`: o aplicativo, sem dependências externas.
- `sw.js` e `app.webmanifest`: instalação no celular e abertura sem internet.
- `banco.sql`: tabelas, permissões e funções do banco no Supabase.

O acesso exige e-mail e senha criados no Supabase. A chave que aparece no código é a pública: ela só permite chamar as funções do banco, que conferem o login e o que cada pessoa pode ver. Nunca coloque aqui a chave `secret` ou `service_role`, senhas ou backups da loja.
