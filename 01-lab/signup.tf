# ==============================================================================
# SELF SIGN-UP: THE POST-CONFIRMATION TRIGGER
# ==============================================================================
#
# The Access policy admits members of the Cognito group "allowed".
# Accounts created on the hosted login page belong to no group, so on
# their own they would sign in and be refused. Cognito calls this Lambda
# once a new account has confirmed its email address, and the Lambda adds
# it to the group. Its first sign-in then carries cognito:groups =
# ["allowed"] and Access lets it through.
#
# To make sign-up approval manual instead, remove lambda_config from the
# user pool: new accounts are then refused until someone adds them to the
# group in the Cognito console.
# ==============================================================================

data "aws_caller_identity" "current" {}

data "archive_file" "post_confirmation" {
  type        = "zip"
  source_file = "${path.module}/code/post_confirmation.py"
  output_path = "${path.module}/build/post_confirmation.zip"
}

# ------------------------------------------------------------------------------
# Role: logs, and adding users to groups in this account's user pools
# ------------------------------------------------------------------------------
# The pool's ARN would be the tightest resource, but the pool refers to
# this function (lambda_config), so the function's role cannot refer back
# to the pool without a cycle. The name pattern below limits it to user
# pools in this account and region.
# ------------------------------------------------------------------------------

resource "aws_iam_role" "post_confirmation" {
  name = "alb-cft-post-confirmation-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "lambda.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "post_confirmation_logs" {
  role       = aws_iam_role.post_confirmation.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

resource "aws_iam_role_policy" "post_confirmation" {
  name = "add-user-to-group"
  role = aws_iam_role.post_confirmation.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "cognito-idp:AdminAddUserToGroup"
      Resource = "arn:aws:cognito-idp:us-east-1:${data.aws_caller_identity.current.account_id}:userpool/*"
    }]
  })
}

resource "aws_lambda_function" "post_confirmation" {
  function_name    = "alb-cft-post-confirmation"
  role             = aws_iam_role.post_confirmation.arn
  runtime          = "python3.14"
  handler          = "post_confirmation.handler"
  filename         = data.archive_file.post_confirmation.output_path
  source_code_hash = data.archive_file.post_confirmation.output_base64sha256
  timeout          = 10

  environment {
    variables = {
      GROUP_NAME = "allowed"
    }
  }
}

# Cognito may invoke the function, but only for this user pool.
resource "aws_lambda_permission" "cognito" {
  statement_id  = "AllowCognitoInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.post_confirmation.function_name
  principal     = "cognito-idp.amazonaws.com"
  source_arn    = aws_cognito_user_pool.lab.arn
}
