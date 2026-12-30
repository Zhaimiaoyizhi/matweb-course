import { defineConfig } from 'vite'
import vue from '@vitejs/plugin-vue'

export default defineConfig(({ mode }) => {
  const live = mode === 'live'
  const server = {
    host: '127.0.0.1', port: live ? 5187 : 5186, strictPort: true,
    proxy: { '/api/': live ? 'http://127.0.0.1:5087' : 'http://127.0.0.1:5086' },
  }
  return { plugins: [vue()], server, preview: server }
})
