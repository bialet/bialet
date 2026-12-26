var target = Request.get("target")
var data = Http.get(target + "/echo?mode=api")
return data[0]["name"]
