import { svelte } from "@sveltejs/vite-plugin-svelte"
import { defineConfig } from "vite"

export default defineConfig(({ mode }) => {
  const isMap = mode === "map"
  const isServe = mode === "serve"
  const isReview = mode === "review"

  return {
    plugins: [svelte()],
    build: {
      outDir: "dist",
      emptyOutDir: false,
      lib: {
        entry: isMap ? "src/map.ts" : isServe ? "src/serve.ts" : isReview ? "src/review.ts" : "src/main.ts",
        name: isMap ? "BobMapClient" : isServe ? "BobServeClient" : isReview ? "BobReviewClient" : "BobPlanClient",
        formats: ["iife"],
        fileName: () => isMap ? "map.js" : isServe ? "serve.js" : isReview ? "review.js" : "plan.js",
        cssFileName: isMap ? "map" : isServe ? "serve" : isReview ? "review" : "plan",
      },
      rollupOptions: {
        output: {
          inlineDynamicImports: true,
        },
      },
    },
  }
})
