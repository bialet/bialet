// Request.post parsed a form body only for POST, so csrfOk was always false on
// PUT/PATCH/DELETE and Request.post("v") returned null there.
Test.new()
  .route("/put-form")
  .method("PUT")
  .postData({"v": "x"})
  .status(200)
  .equals("method:PUT|v:x")

// A JSON body on a non-POST method is not a form and must not populate
// Request.post with JSON fragments.
Test.apiPut("/put-form", {"v": "x"})
  .status(200)
  .equals("method:PUT|v:null")
