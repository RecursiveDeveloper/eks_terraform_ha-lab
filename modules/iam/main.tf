resource "aws_iam_user" "devops_user1" {
  name = "devops_user1"
  path = "/devops/"
}

resource "aws_iam_user" "devops_user2" {
  name = "devops_user2"
  path = "/devops/"
}

resource "aws_iam_user_policy_attachment" "devops_user1_admin" {
  user       = aws_iam_user.devops_user1.name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

resource "aws_iam_user_policy_attachment" "devops_user2_admin" {
  user       = aws_iam_user.devops_user2.name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}
